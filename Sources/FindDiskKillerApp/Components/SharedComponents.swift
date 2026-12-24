import AppKit
import Charts
import FindDiskKillerCore
import SwiftUI

enum VisualEffectLevel: String, CaseIterable, Identifiable, Sendable {
    case low
    case balanced
    case full

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .low: L10n.text("低")
        case .balanced: L10n.text("平衡")
        case .full: L10n.text("完整")
        }
    }

    var localizedSummary: String {
        switch self {
        case .low: L10n.text("关闭材质与动效，降低日常显示资源占用")
        case .balanced: L10n.text("保留卡片玻璃和曲线平滑移动")
        case .full: L10n.text("保留完整玻璃层次和全部界面动效")
        }
    }

    var usesCanvasMaterial: Bool { self == .full }
    var usesSurfaceMaterial: Bool { self != .low }
    var usesShadows: Bool { self != .low }
    var usesChartFills: Bool { self != .low }
    var disablesMotion: Bool { self == .low }
}

private struct VisualEffectLevelEnvironmentKey: EnvironmentKey {
    static let defaultValue = VisualEffectLevel.full
}

extension EnvironmentValues {
    var visualEffectLevel: VisualEffectLevel {
        get { self[VisualEffectLevelEnvironmentKey.self] }
        set { self[VisualEffectLevelEnvironmentKey.self] = newValue }
    }
}

private struct WindowLiveResizeEnvironmentKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isWindowLiveResizing: Bool {
        get { self[WindowLiveResizeEnvironmentKey.self] }
        set { self[WindowLiveResizeEnvironmentKey.self] = newValue }
    }
}

enum InstrumentDesign {
    enum Radius {
        static let panel: CGFloat = 14
        static let control: CGFloat = 6
        static let icon: CGFloat = 7
    }

    enum Spacing {
        static let compact: CGFloat = 6
        static let related: CGFloat = 10
        static let section: CGFloat = 18
        static let page: CGFloat = 20
    }

    enum Stroke {
        static let hairline: CGFloat = 0.6
        static let chart: CGFloat = 1.7
    }

    enum Layout {
        static let diagnosticIdentityWidth: CGFloat = 290
    }

    enum Motion {
        // Keep the sweep shorter than the sampling interval while preserving
        // the instrument's physical left-to-right movement.
        static let sampleTransitionDuration = 0.36
        static let selection = Animation.snappy(duration: 0.24, extraBounce: 0)
        static let feedback = Animation.easeOut(duration: 0.12)
        static let disclosure = Animation.snappy(duration: 0.18, extraBounce: 0)
    }

    enum Energy {
        static let cpuSegments = 10
        static let segmentGap: CGFloat = 1.25
        static let coreGap: CGFloat = 2.5
    }

    enum ColorRole {
        static let cpu = InstrumentInk.accent
        static let read = Color(red: 0.28, green: 0.60, blue: 0.65)
        static let write = Color(red: 0.75, green: 0.47, blue: 0.18)
        static let diskRead = InstrumentInk.accent
        static let diskWrite = InstrumentInk.positive
        static let healthy = InstrumentInk.positive
        static let memory = Color(red: 0.53, green: 0.38, blue: 0.64)
        static let upload = Color(red: 0.45, green: 0.38, blue: 0.65)
        static let warning = Color(red: 0.75, green: 0.24, blue: 0.22)
        static let cleanup = InstrumentInk.positive
    }

    enum Palette {
        static let canvas = adaptiveColor(
            light: NSColor(srgbRed: 0.943, green: 0.954, blue: 0.969, alpha: 1),
            dark: NSColor(srgbRed: 0.049, green: 0.061, blue: 0.084, alpha: 1)
        )
        static let canvasRaised = adaptiveColor(
            light: NSColor(srgbRed: 0.997, green: 0.998, blue: 1, alpha: 1),
            dark: NSColor(srgbRed: 0.094, green: 0.111, blue: 0.142, alpha: 1)
        )
        static let sidebarTint = adaptiveColor(
            light: NSColor(srgbRed: 0.86, green: 0.885, blue: 0.90, alpha: 0.58),
            dark: NSColor(srgbRed: 0.075, green: 0.092, blue: 0.102, alpha: 0.70)
        )

        static func adaptiveColor(light: NSColor, dark: NSColor) -> Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            })
        }
    }
}

/// Static glass surface rendered entirely with shape fills so the composited
/// color is exact and measurable: the `canvasRaised` base matches the tint
/// that `ultraThinMaterial` + the legacy overlays produced, and the highlight
/// gradient keeps the glass sheen. There is no live blur, no tiled texture and
/// no translucent layering, so content updates never re-blur the backdrop.
struct StaticGlassMaterial: View {
    var cornerRadius: CGFloat = 0

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(InstrumentDesign.Palette.canvasRaised)
            .overlay {
                shape.fill(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color.white.opacity(0.045), .clear, Color.black.opacity(0.10)]
                            : [Color.white.opacity(0.30), .clear, Color.black.opacity(0.025)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            }
            .clipShape(shape)
            .accessibilityHidden(true)
    }
}

struct InstrumentCanvas: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isWindowLiveResizing) private var isWindowLiveResizing
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    var body: some View {
        ZStack {
            InstrumentDesign.Palette.canvas
            if visualEffectLevel.usesSurfaceMaterial && !reduceTransparency && !isWindowLiveResizing {
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [InstrumentInk.meter.opacity(0.10), .clear, Color.black.opacity(0.12)]
                        : [Color.white.opacity(0.60), InstrumentInk.meter.opacity(0.028), InstrumentInk.positive.opacity(0.038)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

struct GlassSurface<Content: View>: View {
    let content: Content
    var cornerRadius: CGFloat = InstrumentDesign.Radius.panel
    var padding: CGFloat = InstrumentDesign.Spacing.section

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isWindowLiveResizing) private var isWindowLiveResizing
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    init(
        cornerRadius: CGFloat = InstrumentDesign.Radius.panel,
        padding: CGFloat = InstrumentDesign.Spacing.section,
        @ViewBuilder content: () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.padding = padding
        self.content = content()
    }

    @ViewBuilder
    var body: some View {
        content.padding(padding)
            .background {
                surfaceBackground.shadow(
                    color: .black.opacity(visualEffectLevel.usesShadows && !isWindowLiveResizing
                        ? (colorScheme == .dark ? 0.16 : 0.055) : 0), radius: 5, y: 2
                )
            }
            .overlay { edgeTreatment }
    }

    @ViewBuilder
    private var surfaceBackground: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency || isWindowLiveResizing || !visualEffectLevel.usesSurfaceMaterial {
            shape.fill(InstrumentDesign.Palette.canvasRaised)
        } else {
            shape
                .fill(InstrumentDesign.Palette.canvasRaised)
                .overlay {
                    shape.fill(colorScheme == .dark
                        ? Color.black.opacity(0.16)
                        : Color.white.opacity(0.22)
                    )
                }
                .overlay {
                    shape.fill(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(0.045), .clear, Color.black.opacity(0.10)]
                                : [Color.white.opacity(0.30), .clear, Color.black.opacity(0.025)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                }
        }
    }

    @ViewBuilder
    private var edgeTreatment: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            if !visualEffectLevel.usesSurfaceMaterial {
                shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.30 : 0.10), lineWidth: 0.75)
            } else {
                shape.strokeBorder(
                    Color.primary.opacity(contrast == .increased ? 0.40 : 0.13),
                    lineWidth: contrast == .increased ? 1 : 0.75
                )
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.20 : 0.72),
                            Color.white.opacity(0.025),
                            Color.black.opacity(colorScheme == .dark ? 0.34 : 0.10)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: InstrumentDesign.Stroke.hairline
                )
                shape
                    .inset(by: 1.25)
                    .strokeBorder(
                        Color.white.opacity(colorScheme == .dark ? 0.035 : 0.20),
                        lineWidth: 0.5
                    )
            }
        }
        .accessibilityHidden(true)
    }
}

extension View {
    func glassSurface(
        cornerRadius: CGFloat = InstrumentDesign.Radius.panel,
        padding: CGFloat = InstrumentDesign.Spacing.section
    ) -> some View {
        GlassSurface(cornerRadius: cornerRadius, padding: padding) { self }
    }

    func visualEffectMaterialBackground(_ material: Material) -> some View {
        modifier(VisualEffectMaterialBackgroundModifier())
    }

    func visualEffectMaterialBackground<S: Shape>(_ material: Material, in shape: S) -> some View {
        modifier(VisualEffectShapedMaterialBackgroundModifier(shape: shape))
    }

    func visualEffectShadow(
        color: Color,
        radius: CGFloat,
        x: CGFloat = 0,
        y: CGFloat = 0
    ) -> some View {
        modifier(VisualEffectShadowModifier(color: color, radius: radius, x: x, y: y))
    }
}

private struct VisualEffectShadowModifier: ViewModifier {
    let color: Color
    let radius: CGFloat
    let x: CGFloat
    let y: CGFloat
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    @ViewBuilder
    func body(content: Content) -> some View {
        if visualEffectLevel.usesShadows {
            content.shadow(color: color, radius: radius, x: x, y: y)
        } else {
            content
        }
    }
}

private struct VisualEffectMaterialBackgroundModifier: ViewModifier {
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    @ViewBuilder
    func body(content: Content) -> some View {
        if visualEffectLevel.usesSurfaceMaterial {
            content.background(StaticGlassMaterial())
        } else {
            content.background(InstrumentDesign.Palette.canvasRaised)
        }
    }
}

private struct VisualEffectShapedMaterialBackgroundModifier<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    @ViewBuilder
    func body(content: Content) -> some View {
        if visualEffectLevel.usesSurfaceMaterial {
            content.background { StaticGlassMaterial().clipShape(shape) }
        } else {
            content.background(InstrumentDesign.Palette.canvasRaised, in: shape)
        }
    }
}

struct WindowLiveResizeObserver: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange)
    }

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onChange = onChange
        DispatchQueue.main.async {
            context.coordinator.observe(nsView.window)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    @MainActor
    final class Coordinator {
        var onChange: @MainActor (Bool) -> Void
        private weak var window: NSWindow?
        private var observers: [NSObjectProtocol] = []

        init(onChange: @escaping @MainActor (Bool) -> Void) {
            self.onChange = onChange
        }

        func observe(_ nextWindow: NSWindow?) {
            guard window !== nextWindow else { return }
            stopObserving()
            guard let nextWindow else { return }
            window = nextWindow
            let center = NotificationCenter.default
            observers = [
                center.addObserver(
                    forName: NSWindow.willStartLiveResizeNotification,
                    object: nextWindow,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.onChange(true) }
                },
                center.addObserver(
                    forName: NSWindow.didEndLiveResizeNotification,
                    object: nextWindow,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.onChange(false) }
                }
            ]
            if nextWindow.inLiveResize { onChange(true) }
        }

        func stopObserving() {
            let center = NotificationCenter.default
            observers.forEach(center.removeObserver)
            observers.removeAll()
            window = nil
        }
    }
}

struct DataValue: View {
    let value: String
    let unit: String?
    var size: CGFloat = 36
    var color: Color = .primary
    var weight: Font.Weight = .light

    var body: some View {
        valueLine(size: size)
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
    }

    private func valueLine(size: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(value)
                .font(.system(size: size, weight: weight, design: .default))
                .monospacedDigit()
                .contentTransition(.numericText())
                .lineLimit(1)
                // One text tree scales continuously instead of measuring two copies
                // of every live number and its numeric transition on each sample.
                .minimumScaleFactor(0.50)
            if let unit, !unit.isEmpty {
                Text(unit)
                    .font(.system(size: max(11, size * 0.32), weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .lineLimit(1)
    }
}

struct GlassMetricTile<Value: View, Visualization: View>: View {
    let title: String
    let symbol: String
    let accent: Color
    let accessibilitySummary: String
    @ViewBuilder let value: () -> Value
    @ViewBuilder let visualization: () -> Visualization

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.text(title))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                Spacer(minLength: 8)
                Image(systemName: symbol)
                    .font(.system(size: 19, weight: .light))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(accent.opacity(0.82))
                    .frame(width: 28, height: 24)
                    .background(accent.opacity(0.075), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
            }
            value()
            visualization()
                .frame(maxWidth: .infinity, minHeight: 48, maxHeight: 64)
        }
        .frame(maxWidth: .infinity, minHeight: 158, alignment: .topLeading)
        .glassSurface(padding: 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text(accessibilitySummary))
    }
}

struct MicroHistogram: View {
    let values: [Double?]
    let accent: Color
    var warningThreshold: Double?
    @Environment(\.instrumentReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let finite = values.compactMap { $0 }.filter(\.isFinite)
            let ceiling = max(finite.max() ?? 1, warningThreshold ?? 0, 1)
            let count = max(values.count, 1)
            let gap: CGFloat = 3
            let width = max(2, (geometry.size.width - gap * CGFloat(count - 1)) / CGFloat(count))
            HStack(alignment: .bottom, spacing: gap) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    let normalized = min(1, max(0, (value ?? 0) / ceiling))
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(barColor(value))
                        .frame(width: width, height: max(3, geometry.size.height * normalized))
                        .animation(
                            reduceMotion ? nil : .easeInOut(duration: 0.5),
                            value: normalized
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .accessibilityHidden(true)
    }

    private func barColor(_ value: Double?) -> Color {
        guard let value else { return Color.secondary.opacity(0.14) }
        if let warningThreshold, value > warningThreshold {
            return InstrumentDesign.ColorRole.warning
        }
        return accent.opacity(0.70)
    }
}

struct CPUCoreEnergyBars: View {
    let cores: [CPUCoreUsage]
    @Environment(\.instrumentReduceMotion) private var reduceMotion
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    var body: some View {
        CPUCoreLayerGrid(cores: cores, animates: !reduceMotion && !visualEffectLevel.disablesMotion)
            .accessibilityHidden(true)
    }
}

private struct CPUCoreLayerGrid: NSViewRepresentable {
    let cores: [CPUCoreUsage]
    let animates: Bool

    func makeNSView(context: Context) -> CPUCoreGridView { CPUCoreGridView() }
    func updateNSView(_ view: CPUCoreGridView, context: Context) {
        view.update(cores: cores, animates: animates)
    }
}

/// The fixed grid is drawn once; only per-cell layer transforms change at each sample.
/// Core Animation interpolates them without rebuilding hundreds of SwiftUI nodes.
private final class CPUCoreGridView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    private let backgroundGrid = CAShapeLayer()
    private var cells: [CAShapeLayer] = []
    private var cores: [CPUCoreUsage] = []
    private var renderedSize = CGSize.zero
    private var renderedCount = -1

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(backgroundGrid)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    func update(cores: [CPUCoreUsage], animates: Bool) {
        let changed = self.cores.map(\.percent) != cores.map(\.percent)
        self.cores = cores
        if renderedSize != bounds.size || renderedCount != cores.count { rebuildGrid() }
        else if changed { updateLevels(animates: animates) }
        if !animates { cells.forEach { $0.removeAllAnimations() } }
    }

    override func layout() {
        super.layout()
        if renderedSize != bounds.size { rebuildGrid() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuildGrid()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rebuildGrid()
    }

    private func rebuildGrid() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        renderedSize = bounds.size
        renderedCount = cores.count
        let segments = InstrumentDesign.Energy.cpuSegments
        let count = max(cores.count, 1)
        let columnGap = min(CGFloat(4), max(InstrumentDesign.Energy.coreGap, bounds.width / 90))
        let width = max(3, (bounds.width - columnGap * CGFloat(count - 1)) / CGFloat(count))
        let rowGap = InstrumentDesign.Energy.segmentGap
        let height = max(1.5, (bounds.height - rowGap * CGFloat(segments - 1)) / CGFloat(segments))
        let radius = min(1.35, height * 0.28, width * 0.18)
        let shape = CGPath(roundedRect: CGRect(x: 0, y: 0, width: width, height: height),
                           cornerWidth: radius, cornerHeight: radius, transform: nil)
        let grid = CGMutablePath()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundGrid.contentsScale = window?.backingScaleFactor ?? 2
        while cells.count < cores.count * segments {
            let cell = CAShapeLayer()
            cell.anchorPoint = CGPoint(x: 0.5, y: 1)
            layer?.addSublayer(cell)
            cells.append(cell)
        }
        while cells.count > cores.count * segments { cells.removeLast().removeFromSuperlayer() }
        for column in cores.indices {
            for row in 0..<segments {
                let rect = CGRect(x: CGFloat(column) * (width + columnGap),
                                  y: bounds.height - height - CGFloat(row) * (height + rowGap),
                                  width: width, height: height)
                grid.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
                let cell = cells[column * segments + row]
                cell.contentsScale = window?.backingScaleFactor ?? 2
                cell.bounds = CGRect(origin: .zero, size: rect.size)
                cell.position = CGPoint(x: rect.midX, y: rect.maxY)
                cell.path = shape
                cell.removeAllAnimations()
            }
        }
        backgroundGrid.path = grid
        effectiveAppearance.performAsCurrentDrawingAppearance {
            backgroundGrid.fillColor = NSColor.secondaryLabelColor.withAlphaComponent(0.12).cgColor
            backgroundGrid.strokeColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
        }
        backgroundGrid.lineWidth = 0.5
        CATransaction.commit()
        updateLevels(animates: false)
    }

    private func updateLevels(animates: Bool) {
        let segments = InstrumentDesign.Energy.cpuSegments
        guard cells.count == cores.count * segments else { return }
        let animate = animates && window?.occlusionState.contains(.visible) == true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for (column, core) in cores.enumerated() {
                let fraction = core.percent.isFinite ? min(1, max(0, core.percent / 100)) : 0
                let color = NSColor(core.percent > 80 ? InstrumentDesign.ColorRole.warning : InstrumentDesign.ColorRole.cpu)
                    .withAlphaComponent(0.78).cgColor
                for row in 0..<segments {
                    let cell = cells[column * segments + row]
                    let activation = min(1, max(0, fraction * Double(segments) - Double(row)))
                    let oldScale = cell.presentation()?.transform.m22 ?? cell.transform.m22
                    cell.transform = CATransform3DMakeScale(1, activation, 1)
                    cell.fillColor = color
                    if animate, abs(oldScale - activation) > 0.0001 {
                        let animation = CABasicAnimation(keyPath: "transform.scale.y")
                        animation.fromValue = oldScale
                        animation.toValue = activation
                        animation.duration = 0.48
                        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                        cell.add(animation, forKey: "activation")
                    }
                }
            }
        }
        CATransaction.commit()
    }
}

private struct InstrumentSparklineSample: Identifiable {
    let id: Int
    let value: Double?
}

private struct StreamingSparklineShape: Shape {
    let values: [Double?]
    let capacity: Int
    let baseCount: Int
    let closesToBaseline: Bool
    var phase: Double
    var lowerBound: Double
    var upperBound: Double

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(phase, AnimatablePair(lowerBound, upperBound)) }
        set {
            phase = newValue.first
            lowerBound = newValue.second.first
            upperBound = newValue.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        var result = Path()
        let resolvedCapacity = max(capacity, baseCount, 2)
        let denominator = CGFloat(resolvedCapacity - 1)
        let firstSlot = resolvedCapacity - baseCount
        let valueSpan = max(upperBound - lowerBound, 1)
        var segment: [CGPoint] = []

        func point(index: Int, value: Double) -> CGPoint {
            let slot = CGFloat(firstSlot + index) - CGFloat(phase)
            let x = slot / denominator * rect.width
            let normalized = (value - lowerBound) / valueSpan
            return CGPoint(x: x, y: rect.maxY - CGFloat(normalized) * rect.height)
        }

        func appendSegment(_ points: [CGPoint], to path: inout Path) {
            guard let first = points.first, let last = points.last else { return }
            path.move(to: first)
            if points.count == 1, !closesToBaseline {
                path.move(to: CGPoint(x: first.x - 1.5, y: first.y))
                path.addLine(to: CGPoint(x: first.x + 1.5, y: first.y))
                return
            }
            for point in points.dropFirst() { path.addLine(to: point) }
            if closesToBaseline {
                path.addLine(to: CGPoint(x: last.x, y: rect.maxY))
                path.addLine(to: CGPoint(x: first.x, y: rect.maxY))
                path.closeSubpath()
            }
        }

        for (index, value) in values.enumerated() {
            guard let value, value.isFinite else {
                appendSegment(segment, to: &result)
                segment.removeAll(keepingCapacity: true)
                continue
            }
            segment.append(point(index: index, value: value))
        }
        appendSegment(segment, to: &result)
        return result
    }
}

struct InstrumentSparkline: View {
    let values: [Double?]
    let color: Color
    let capacity: Int
    @State private var samples: [InstrumentSparklineSample]
    @State private var nextSampleID: Int
    @State private var layoutBaseCount: Int
    @State private var scrollProgress = 0.0
    @State private var transitionTask: Task<Void, Never>?
    @Environment(\.instrumentReduceMotion) private var reduceMotion
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    init(values: [Double?], color: Color, capacity: Int? = nil) {
        self.values = values
        self.color = color
        self.capacity = max(capacity ?? values.count, 2)
        let initial = values.enumerated().map {
            InstrumentSparklineSample(id: $0.offset, value: $0.element)
        }
        _samples = State(initialValue: initial)
        _nextSampleID = State(initialValue: initial.count)
        _layoutBaseCount = State(initialValue: initial.count)
    }

    var body: some View {
        ZStack {
            if visualEffectLevel.usesChartFills {
                sparklineShape(closesToBaseline: true)
                    .fill(color.opacity(0.13))
            }
            sparklineShape(closesToBaseline: false)
                .stroke(
                    color,
                    style: StrokeStyle(
                        lineWidth: InstrumentDesign.Stroke.chart,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
        }
        .clipped()
        .onChange(of: values) { _, nextValues in
            updateSamples(nextValues)
        }
        .onDisappear { transitionTask?.cancel() }
        .accessibilityHidden(true)
    }

    private func sparklineShape(closesToBaseline: Bool) -> StreamingSparklineShape {
        StreamingSparklineShape(
            values: samples.map(\.value),
            capacity: capacity,
            baseCount: layoutBaseCount,
            closesToBaseline: closesToBaseline,
            phase: scrollProgress,
            lowerBound: lowerBound,
            upperBound: upperBound
        )
    }

    private var lowerBound: Double {
        let finite = samples.compactMap(\.value).filter(\.isFinite)
        return min(0, finite.min() ?? 0)
    }

    private var upperBound: Double {
        let finite = samples.compactMap(\.value).filter(\.isFinite)
        let low = lowerBound
        let high = finite.max() ?? 1
        return max(high, low + max(abs(high) * 0.08, 1))
    }

    private func updateSamples(_ nextValues: [Double?]) {
        transitionTask?.cancel()
        let currentValues = samples.map(\.value)
        guard currentValues != nextValues else { return }

        let isRolling = currentValues.count == nextValues.count
            && currentValues.count > 1
            && Array(currentValues.dropFirst()) == Array(nextValues.dropLast())
        let isGrowing = nextValues.count == currentValues.count + 1
            && Array(nextValues.dropLast()) == currentValues
        guard !reduceMotion, !visualEffectLevel.disablesMotion, isRolling || isGrowing else {
            replaceSamples(with: nextValues)
            return
        }

        let latest = nextValues[nextValues.count - 1]
        layoutBaseCount = currentValues.count
        withAnimation(.easeInOut(duration: InstrumentDesign.Motion.sampleTransitionDuration)) {
            samples.append(InstrumentSparklineSample(id: nextSampleID, value: latest))
            scrollProgress = 1
        }
        nextSampleID += 1
        transitionTask = Task { @MainActor in
            try? await Task.sleep(
                for: .seconds(InstrumentDesign.Motion.sampleTransitionDuration)
            )
            guard !Task.isCancelled else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if isRolling { samples.removeFirst() }
                layoutBaseCount = nextValues.count
                scrollProgress = 0
            }
        }
    }

    private func replaceSamples(with nextValues: [Double?]) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let currentValues = samples.map(\.value)
            if nextValues.count == currentValues.count + 1,
               Array(nextValues.dropLast()) == currentValues {
                samples.append(InstrumentSparklineSample(
                    id: nextSampleID,
                    value: nextValues[nextValues.count - 1]
                ))
                nextSampleID += 1
            } else {
                var sampleID = nextSampleID
                samples = nextValues.map { value in
                    defer { sampleID += 1 }
                    return InstrumentSparklineSample(id: sampleID, value: value)
                }
                nextSampleID = sampleID
            }
            layoutBaseCount = nextValues.count
            scrollProgress = 0
        }
    }
}

private struct DiskTimelineSample: Identifiable, Equatable {
    let id: Int
    let read: Double?
    let write: Double?
}

struct DiskIOSparkline: View {
    let read: [Double?]
    let write: [Double?]
    let capacity: Int
    @State private var samples: [DiskTimelineSample]
    @State private var nextSampleID: Int
    @State private var layoutBaseCount: Int
    @State private var scrollProgress = 0.0
    @State private var transitionTask: Task<Void, Never>?
    @Environment(\.instrumentReduceMotion) private var reduceMotion
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    init(read: [Double?], write: [Double?], capacity: Int) {
        self.read = read
        self.write = write
        self.capacity = max(capacity, 2)
        let initial = Self.makeSamples(read: read, write: write, startingAt: 0)
        _samples = State(initialValue: initial)
        _nextSampleID = State(initialValue: initial.count)
        _layoutBaseCount = State(initialValue: initial.count)
    }

    var body: some View {
        ZStack {
            if visualEffectLevel.usesChartFills {
                shape(values: samples.map(\.read), closesToBaseline: true)
                    .fill(InstrumentDesign.ColorRole.diskRead.opacity(0.10))
                shape(values: samples.map(\.write), closesToBaseline: true)
                    .fill(InstrumentDesign.ColorRole.diskWrite.opacity(0.12))
            }
            shape(values: samples.map(\.read), closesToBaseline: false)
                .stroke(
                    InstrumentDesign.ColorRole.diskRead.opacity(0.88),
                    style: StrokeStyle(
                        lineWidth: InstrumentDesign.Stroke.chart,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
            shape(values: samples.map(\.write), closesToBaseline: false)
                .stroke(
                    InstrumentDesign.ColorRole.diskWrite,
                    style: StrokeStyle(
                        lineWidth: InstrumentDesign.Stroke.chart,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
        }
        .clipped()
        .onChange(of: inputSamples) { _, next in updateSamples(next) }
        .onDisappear { transitionTask?.cancel() }
        .accessibilityHidden(true)
    }

    private var inputSamples: [DiskTimelineSample] {
        Self.makeSamples(read: read, write: write, startingAt: 0)
    }

    private var bounds: (lower: Double, upper: Double) {
        let finite = samples
            .flatMap { [$0.read, $0.write] }
            .compactMap { $0 }
            .filter(\.isFinite)
        let lower = min(0, finite.min() ?? 0)
        let high = finite.max() ?? 1
        return (lower, max(high, lower + max(abs(high) * 0.08, 1)))
    }

    private func shape(
        values: [Double?],
        closesToBaseline: Bool
    ) -> StreamingSparklineShape {
        StreamingSparklineShape(
            values: values,
            capacity: capacity,
            baseCount: layoutBaseCount,
            closesToBaseline: closesToBaseline,
            phase: scrollProgress,
            lowerBound: bounds.lower,
            upperBound: bounds.upper
        )
    }

    private func updateSamples(_ next: [DiskTimelineSample]) {
        transitionTask?.cancel()
        let currentValues = samples.map { ($0.read, $0.write) }
        let incomingValues = next.map { ($0.read, $0.write) }
        guard !valuesEqual(currentValues, incomingValues) else { return }

        let isRolling = currentValues.count == incomingValues.count
            && currentValues.count > 1
            && valuesEqual(
                Array(currentValues.dropFirst()),
                Array(incomingValues.dropLast())
            )
        let isGrowing = incomingValues.count == currentValues.count + 1
            && valuesEqual(Array(incomingValues.dropLast()), currentValues)
        guard !reduceMotion,
              !visualEffectLevel.disablesMotion,
              isRolling || isGrowing,
              let latest = incomingValues.last else {
            replaceSamples(with: incomingValues)
            return
        }

        layoutBaseCount = currentValues.count
        withAnimation(.easeInOut(duration: InstrumentDesign.Motion.sampleTransitionDuration)) {
            samples.append(DiskTimelineSample(
                id: nextSampleID,
                read: latest.0,
                write: latest.1
            ))
            scrollProgress = 1
        }
        nextSampleID += 1
        transitionTask = Task { @MainActor in
            try? await Task.sleep(
                for: .seconds(InstrumentDesign.Motion.sampleTransitionDuration)
            )
            guard !Task.isCancelled else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if isRolling { samples.removeFirst() }
                layoutBaseCount = incomingValues.count
                scrollProgress = 0
            }
        }
    }

    private func replaceSamples(with values: [(Double?, Double?)]) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let currentValues = samples.map { ($0.read, $0.write) }
            if values.count == currentValues.count + 1,
               valuesEqual(Array(values.dropLast()), currentValues) {
                let latest = values[values.count - 1]
                samples.append(DiskTimelineSample(
                    id: nextSampleID,
                    read: latest.0,
                    write: latest.1
                ))
                nextSampleID += 1
            } else {
                var sampleID = nextSampleID
                samples = values.map { value in
                    defer { sampleID += 1 }
                    return DiskTimelineSample(
                        id: sampleID,
                        read: value.0,
                        write: value.1
                    )
                }
                nextSampleID = sampleID
            }
            layoutBaseCount = values.count
            scrollProgress = 0
        }
    }

    private func valuesEqual(
        _ lhs: [(Double?, Double?)],
        _ rhs: [(Double?, Double?)]
    ) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.0.0 == $0.1.0 && $0.0.1 == $0.1.1
        }
    }

    private static func makeSamples(
        read: [Double?],
        write: [Double?],
        startingAt firstID: Int
    ) -> [DiskTimelineSample] {
        let count = max(read.count, write.count)
        return (0..<count).map { index in
            DiskTimelineSample(
                id: firstID + index,
                read: read.indices.contains(index) ? read[index] : nil,
                write: write.indices.contains(index) ? write[index] : nil
            )
        }
    }
}

private struct NetworkTimelineSample: Identifiable, Equatable {
    let id: Int
    let receive: Double?
    let send: Double?
}

private struct StreamingNetworkBarsShape: Shape {
    let values: [Double?]
    let capacity: Int
    let baseCount: Int
    let drawsAboveAxis: Bool
    var phase: Double
    var maximum: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(phase, maximum) }
        set {
            phase = newValue.first
            maximum = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let resolvedCapacity = max(capacity, baseCount, 1)
        let step = rect.width / CGFloat(resolvedCapacity)
        let firstSlot = resolvedCapacity - baseCount
        let gap = min(CGFloat(2.5), step * 0.35)
        let barWidth = max(1, step - gap)
        let axisY = rect.midY
        let availableHeight = rect.height * 0.47

        for (index, value) in values.enumerated() {
            let normalized = min(1, max(0, (value ?? 0) / max(maximum, 1)))
            let height = max(0.75, availableHeight * CGFloat(normalized))
            let x = (CGFloat(firstSlot + index) - CGFloat(phase)) * step + gap / 2
            let y = drawsAboveAxis ? axisY - height : axisY
            path.addRoundedRect(
                in: CGRect(x: x, y: y, width: barWidth, height: height),
                cornerSize: CGSize(width: 1.2, height: 1.2)
            )
        }
        return path
    }
}

struct BidirectionalNetworkBars: View {
    let receive: [Double?]
    let send: [Double?]
    let capacity: Int
    @State private var samples: [NetworkTimelineSample]
    @State private var nextSampleID: Int
    @State private var layoutBaseCount: Int
    @State private var scrollProgress = 0.0
    @State private var transitionTask: Task<Void, Never>?
    @Environment(\.instrumentReduceMotion) private var reduceMotion
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    init(receive: [Double?], send: [Double?], capacity: Int? = nil) {
        self.receive = receive
        self.send = send
        self.capacity = max(capacity ?? max(receive.count, send.count), 1)
        let initial = Self.makeSamples(receive: receive, send: send, startingAt: 0)
        _samples = State(initialValue: initial)
        _nextSampleID = State(initialValue: initial.count)
        _layoutBaseCount = State(initialValue: initial.count)
    }

    var body: some View {
        ZStack {
            networkShape(values: samples.map(\.send), drawsAboveAxis: true)
                .fill(InstrumentDesign.ColorRole.upload.opacity(0.68))
            networkShape(values: samples.map(\.receive), drawsAboveAxis: false)
                .fill(InstrumentDesign.ColorRole.read.opacity(0.72))
            Rectangle()
                .fill(Color.secondary.opacity(0.26))
                .frame(height: 0.75)
        }
        .clipped()
        .onChange(of: timelineValues) { _, nextValues in
            updateSamples(nextValues)
        }
        .onDisappear { transitionTask?.cancel() }
        .accessibilityHidden(true)
    }

    private func networkShape(
        values: [Double?],
        drawsAboveAxis: Bool
    ) -> StreamingNetworkBarsShape {
        StreamingNetworkBarsShape(
            values: values,
            capacity: capacity,
            baseCount: layoutBaseCount,
            drawsAboveAxis: drawsAboveAxis,
            phase: scrollProgress,
            maximum: maximum
        )
    }

    private var maximum: Double {
        max(samples.flatMap { [$0.receive, $0.send] }.compactMap { $0 }.max() ?? 1, 1)
    }

    private var timelineValues: [NetworkTimelineSample] {
        Self.makeSamples(receive: receive, send: send, startingAt: 0)
    }

    private func updateSamples(_ nextValues: [NetworkTimelineSample]) {
        transitionTask?.cancel()
        let currentValues = samples.map { ($0.receive, $0.send) }
        let incomingValues = nextValues.map { ($0.receive, $0.send) }
        guard !timelineValuesEqual(currentValues, incomingValues) else { return }

        let exactRolling = currentValues.count == incomingValues.count
            && currentValues.count > 1
            && Array(currentValues.dropFirst()).elementsEqual(
                Array(incomingValues.dropLast()),
                by: { $0.0 == $1.0 && $0.1 == $1.1 }
            )
        let fixedWindowRolling = currentValues.count == incomingValues.count
            && currentValues.count >= capacity
            && currentValues.count > 1
        let isRolling = exactRolling || fixedWindowRolling
        let isGrowing = incomingValues.count == currentValues.count + 1
            && timelineValuesEqual(Array(incomingValues.dropLast()), currentValues)
        guard !reduceMotion,
              !visualEffectLevel.disablesMotion,
              isRolling || isGrowing,
              let latest = incomingValues.last else {
            replaceSamples(with: incomingValues)
            return
        }

        layoutBaseCount = currentValues.count
        withAnimation(.easeInOut(duration: InstrumentDesign.Motion.sampleTransitionDuration)) {
            samples.append(NetworkTimelineSample(
                id: nextSampleID,
                receive: latest.0,
                send: latest.1
            ))
            scrollProgress = 1
        }
        nextSampleID += 1
        transitionTask = Task { @MainActor in
            try? await Task.sleep(
                for: .seconds(InstrumentDesign.Motion.sampleTransitionDuration)
            )
            guard !Task.isCancelled else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if isRolling { samples.removeFirst() }
                layoutBaseCount = incomingValues.count
                scrollProgress = 0
            }
        }
    }

    private func replaceSamples(with values: [(Double?, Double?)]) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let currentValues = samples.map { ($0.receive, $0.send) }
            if values.count == currentValues.count + 1,
               timelineValuesEqual(Array(values.dropLast()), currentValues) {
                let latest = values[values.count - 1]
                samples.append(NetworkTimelineSample(
                    id: nextSampleID,
                    receive: latest.0,
                    send: latest.1
                ))
                nextSampleID += 1
            } else {
                var sampleID = nextSampleID
                samples = values.map { value in
                    defer { sampleID += 1 }
                    return NetworkTimelineSample(
                        id: sampleID,
                        receive: value.0,
                        send: value.1
                    )
                }
                nextSampleID = sampleID
            }
            layoutBaseCount = values.count
            scrollProgress = 0
        }
    }

    private func timelineValuesEqual(
        _ lhs: [(Double?, Double?)],
        _ rhs: [(Double?, Double?)]
    ) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.0.0 == $0.1.0 && $0.0.1 == $0.1.1
        }
    }

    private static func makeSamples(
        receive: [Double?],
        send: [Double?],
        startingAt firstID: Int
    ) -> [NetworkTimelineSample] {
        let count = max(receive.count, send.count)
        return (0..<count).map { index in
            NetworkTimelineSample(
                id: firstID + index,
                receive: receive.indices.contains(index) ? receive[index] : nil,
                send: send.indices.contains(index) ? send[index] : nil
            )
        }
    }
}

struct MemoryDonut: View {
    let used: UInt64
    let total: UInt64
    var color = InstrumentDesign.ColorRole.memory
    @Environment(\.instrumentReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.18), lineWidth: 8)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(color.opacity(0.78), style: StrokeStyle(lineWidth: 8, lineCap: .butt))
                .rotationEffect(.degrees(-90))
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 0.55),
                    value: fraction
                )
        }
        .accessibilityHidden(true)
    }

    private var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(used) / Double(total))
    }
}

struct SegmentedEnergyMeter: View {
    let fraction: Double
    let color: Color
    var segments = 10
    var threshold: Double?
    @Environment(\.instrumentReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<segments, id: \.self) { index in
                let segmentEnd = Double(index + 1) / Double(segments)
                RoundedRectangle(cornerRadius: 2)
                    .fill(fillColor(segmentEnd))
                    .overlay {
                        RoundedRectangle(cornerRadius: 2)
                            .strokeBorder(Color.primary.opacity(0.05), lineWidth: 0.5)
                    }
            }
        }
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.48),
            value: fraction
        )
        .accessibilityHidden(true)
    }

    private func fillColor(_ segmentEnd: Double) -> Color {
        guard segmentEnd <= max(0, min(1, fraction)) else {
            return Color.secondary.opacity(0.15)
        }
        if let threshold, segmentEnd > threshold {
            return InstrumentDesign.ColorRole.warning.opacity(0.84)
        }
        return color.opacity(0.74)
    }
}

struct GlassSegmentedControl<Selection: Hashable, Content: View>: View {
    let title: String
    @Binding var selection: Selection
    @ViewBuilder let content: () -> Content

    init(
        _ title: String,
        selection: Binding<Selection>,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        _selection = selection
        self.content = content
    }

    var body: some View {
        Picker(L10n.text(title), selection: $selection) {
            content()
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .tint(Color.secondary.opacity(0.72))
        .accentColor(Color.secondary.opacity(0.72))
        .padding(2)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(0.48),
            in: RoundedRectangle(cornerRadius: InstrumentDesign.Radius.control)
        )
        .overlay {
            RoundedRectangle(cornerRadius: InstrumentDesign.Radius.control)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6)
        }
        .accessibilityLabel(L10n.text(title))
    }
}

enum AppActionButtonKind {
    case primary
    case secondary
    case destructive
}

enum AppActionButtonSize {
    case compact
    case regular
    case large

    var minimumHeight: CGFloat {
        switch self {
        case .compact: 30
        case .regular: 34
        case .large: 38
        }
    }

    fileprivate var horizontalPadding: CGFloat {
        switch self {
        case .compact: 10
        case .regular: 13
        case .large: 16
        }
    }

    fileprivate var font: Font {
        switch self {
        case .compact: .caption.weight(.semibold)
        case .regular: .callout.weight(.semibold)
        case .large: .body.weight(.semibold)
        }
    }

    fileprivate var cornerRadius: CGFloat {
        self == .compact ? 6 : 7
    }
}

struct AppActionButtonStyle: ButtonStyle {
    let kind: AppActionButtonKind
    var size: AppActionButtonSize = .regular

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        AppActionButtonBody(
            label: configuration.label,
            kind: kind,
            size: size,
            isEnabled: isEnabled,
            isPressed: configuration.isPressed
        )
    }
}

private struct AppActionButtonBody<Label: View>: View {
    let label: Label
    let kind: AppActionButtonKind
    let size: AppActionButtonSize
    let isEnabled: Bool
    let isPressed: Bool

    @State private var isHovering = false
    @Environment(\.instrumentReduceMotion) private var reduced

    var body: some View {
        label
            .font(size.font)
            .lineLimit(1)
            .padding(.horizontal, size.horizontalPadding)
            .frame(minHeight: size.minimumHeight)
            .foregroundStyle(foregroundColor)
            .background(backgroundColor, in: RoundedRectangle(cornerRadius: size.cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: size.cornerRadius)
                    .stroke(borderColor, lineWidth: kind == .secondary ? 0.75 : 0.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: size.cornerRadius))
            .opacity(isEnabled ? 1 : 0.46)
            .scaleEffect(isPressed && !reduced ? 0.985 : 1)
            .animation(reduced ? nil : .easeOut(duration: 0.1), value: isPressed)
            .animation(reduced ? nil : .easeOut(duration: 0.12), value: isHovering)
            .onHover { isHovering = $0 }
    }

    private var foregroundColor: Color {
        switch kind {
        case .primary: InstrumentInk.onPrimary
        case .destructive: .white
        case .secondary: .primary
        }
    }

    private var backgroundColor: Color {
        switch kind {
        case .primary:
            return (isHovering ? InstrumentInk.accent : InstrumentInk.primaryButton).opacity(isPressed ? 0.84 : 1)
        case .secondary:
            if isPressed { return Color.primary.opacity(0.13) }
            if isHovering { return Color.primary.opacity(0.09) }
            return Color(nsColor: .controlBackgroundColor).opacity(0.92)
        case .destructive:
            return Color.red.opacity(isPressed ? 0.78 : isHovering ? 0.9 : 1)
        }
    }

    private var borderColor: Color {
        switch kind {
        case .primary: .clear
        case .secondary: Color(nsColor: .separatorColor).opacity(0.9)
        case .destructive: .white.opacity(0.2)
        }
    }
}

struct AppIconButtonStyle: ButtonStyle {
    var size: CGFloat = 30
    var isFramed = true
    var tint: Color? = nil

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        AppIconButtonBody(
            label: configuration.label,
            size: size,
            isFramed: isFramed,
            tint: tint,
            isEnabled: isEnabled,
            isPressed: configuration.isPressed
        )
    }
}

private struct AppIconButtonBody<Label: View>: View {
    let label: Label
    let size: CGFloat
    let isFramed: Bool
    let tint: Color?
    let isEnabled: Bool
    let isPressed: Bool

    @State private var isHovering = false

    var body: some View {
        label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(tint ?? .primary)
            .frame(width: size, height: size)
            .background(backgroundColor, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                if isFramed {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(nsColor: .separatorColor).opacity(0.72), lineWidth: 0.5)
                }
            }
            .overlay(alignment: .top) {
                if isFramed {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
                        .mask(Rectangle().frame(height: 8).frame(maxHeight: .infinity, alignment: .top))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .opacity(isEnabled ? 1 : 0.42)
            .scaleEffect(isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.1), value: isPressed)
            .animation(.easeOut(duration: 0.12), value: isHovering)
            .onHover { isHovering = $0 }
    }

    private var backgroundColor: Color {
        guard isFramed else {
            if isPressed { return Color.primary.opacity(0.10) }
            return isHovering ? Color.primary.opacity(0.07) : .clear
        }
        if let tint {
            if isPressed { return tint.opacity(0.22) }
            if isHovering { return tint.opacity(0.16) }
            return tint.opacity(0.10)
        }
        if isPressed { return Color.primary.opacity(0.14) }
        if isHovering { return Color.primary.opacity(0.1) }
        return Color(nsColor: .controlBackgroundColor).opacity(0.78)
    }
}

struct SectionHeading<Trailing: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let trailing: () -> Trailing

    init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text(title))
                    .font(.headline)
                if let subtitle {
                    Text(L10n.text(subtitle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            trailing()
        }
    }
}

enum InstrumentPageHeaderLayout {
    static let titleSize: CGFloat = 24
    static let titleLine: CGFloat = 32
    static let minimumHeight: CGFloat = 48
    static let titleInset = (minimumHeight - titleLine) / 2
    static let horizontalPadding = InstrumentDesign.Spacing.page
    static let topPadding: CGFloat = 12
    static let bottomPadding: CGFloat = 10
    static let wideSpacing: CGFloat = 18
    static let compactSpacing: CGFloat = 10
}

/// Keep the first line in place even when controls wrap or a status line appears.
struct InstrumentPageTitle: View {
    let key: String
    init(_ key: String) { self.key = key }

    var body: some View {
        Text(L10n.text(key))
            .font(.system(size: InstrumentPageHeaderLayout.titleSize, weight: .semibold))
            .foregroundStyle(InstrumentInk.strong)
            .lineLimit(1)
            .frame(height: InstrumentPageHeaderLayout.titleLine, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    func pageHeaderInsets() -> some View {
        frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.horizontal, InstrumentPageHeaderLayout.horizontalPadding)
            .padding(.top, InstrumentPageHeaderLayout.topPadding)
            .padding(.bottom, InstrumentPageHeaderLayout.bottomPadding)
    }
}

/// A frameless page header that follows the layout rhythm of the Now page.
/// The title and page controls share a row when space allows and stack without
/// turning the page-level navigation into a separate panel at narrow widths.
struct InstrumentPageHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let trailing: () -> Trailing

    init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        InstrumentPageHeaderResponsiveLayout() {
            titleBlock
                .fixedSize(horizontal: true, vertical: false)
            trailing()
        }
        .pageHeaderInsets()
        .accessibilityElement(children: .contain)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            InstrumentPageTitle(title)
            if let subtitle {
                Text(L10n.text(subtitle))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
        }
    }
}

struct InstrumentPageHeaderResponsiveLayout: Layout {
    struct Cache {
        var titleSize: CGSize
        var trailingSize: CGSize
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(
            titleSize: idealSize(at: 0, in: subviews),
            trailingSize: idealSize(at: 1, in: subviews)
        )
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.titleSize = idealSize(at: 0, in: subviews)
        cache.trailingSize = idealSize(at: 1, in: subviews)
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        let contentWidth = cache.titleSize.width
            + InstrumentPageHeaderLayout.wideSpacing
            + cache.trailingSize.width
        let availableWidth = proposal.width ?? contentWidth

        let layout = Self.placement(width: availableWidth, title: cache.titleSize, controls: cache.trailingSize)
        if layout.stacked, subviews.count > 1 {
            let fitted = subviews[1].sizeThatFits(.init(width: availableWidth, height: nil))
            return CGSize(width: availableWidth, height: layout.controlsY + fitted.height)
        }
        return CGSize(width: availableWidth, height: layout.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard let title = subviews.first else { return }
        let layout = Self.placement(width: bounds.width, title: cache.titleSize, controls: cache.trailingSize)
        title.place(at: CGPoint(x: bounds.minX, y: bounds.minY + layout.titleY),
                    anchor: .topLeading, proposal: ProposedViewSize(cache.titleSize))
        guard subviews.count > 1 else { return }
        subviews[1].place(
            at: CGPoint(x: layout.stacked ? bounds.minX : bounds.maxX, y: bounds.minY + layout.controlsY),
            anchor: layout.stacked ? .topLeading : .topTrailing,
            proposal: layout.stacked ? .init(width: bounds.width, height: nil) : ProposedViewSize(cache.trailingSize)
        )
    }

    static func placement(width: CGFloat, title: CGSize, controls: CGSize)
        -> (titleY: CGFloat, controlsY: CGFloat, height: CGFloat, stacked: Bool) {
        let inset = InstrumentPageHeaderLayout.titleInset
        let stacked = controls != .zero && !usesHorizontalLayout(
            availableWidth: width, titleWidth: title.width, trailingWidth: controls.width
        )
        let y = stacked ? inset + title.height + InstrumentPageHeaderLayout.compactSpacing
                        : max(0, (InstrumentPageHeaderLayout.minimumHeight - controls.height) / 2)
        return (inset, y, max(InstrumentPageHeaderLayout.minimumHeight, inset + title.height, y + controls.height), stacked)
    }

    static func usesHorizontalLayout(
        availableWidth: CGFloat,
        titleWidth: CGFloat,
        trailingWidth: CGFloat
    ) -> Bool {
        titleWidth + InstrumentPageHeaderLayout.wideSpacing + trailingWidth <= availableWidth
    }

    private func idealSize(at index: Int, in subviews: Subviews) -> CGSize {
        guard subviews.indices.contains(index) else { return .zero }
        return subviews[index].sizeThatFits(.unspecified)
    }
}

extension InstrumentPageHeader where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.init(title, subtitle: subtitle) { EmptyView() }
    }
}

extension SectionHeading where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.init(title, subtitle: subtitle) { EmptyView() }
    }
}

struct MetricValue: View {
    let title: String
    let value: String
    let glyph: InstrumentGlyph
    let color: Color

    var body: some View {
        HStack(spacing: 10) {
            glyph.icon(18, weight: 1.95).foregroundStyle(color)
                .frame(width: 30, height: 30)
                .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text(title))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(L10n.text(value))
                    .font(.system(size: 17, weight: .semibold).monospacedDigit())
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct EvidenceLabel: View {
    let text: String
    let symbol: String
    var color: Color = .secondary

    var body: some View {
        Label(L10n.text(text), systemImage: symbol)
            .font(.caption)
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

struct NetworkMetricValue: View {
    let download: Double
    let upload: Double
    let isAvailable: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "network")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.green)
                .frame(width: 22, height: 22)
                .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("网络 · 最近 5 秒"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isAvailable {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            networkRate(download, symbol: "arrow.down", color: .green)
                            networkRate(upload, symbol: "arrow.up", color: .indigo)
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        VStack(alignment: .leading, spacing: 1) {
                            networkRate(download, symbol: "arrow.down", color: .green)
                            networkRate(upload, symbol: "arrow.up", color: .indigo)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                } else {
                    Text(L10n.text("采样缺口"))
                        .font(.callout.weight(.semibold))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func networkRate(_ value: Double, symbol: String, color: Color) -> some View {
        Label(ByteRateFormatter.rate(value), systemImage: symbol)
            .font(.system(.callout, design: .monospaced, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

private struct InstrumentReduceMotionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var instrumentReduceMotion: Bool {
        get { accessibilityReduceMotion || visualEffectLevel.disablesMotion || isWindowLiveResizing
            || !isCachedPageActive || self[InstrumentReduceMotionKey.self] }
        set { self[InstrumentReduceMotionKey.self] = newValue }
    }
}

private struct WindowMotionScope: ViewModifier {
    @State private var visible = false
    @Environment(\.instrumentReduceMotion) var suppressed
    func body(content: Content) -> some View {
        content.environment(\.instrumentReduceMotion, !visible || suppressed)
            .transaction { transaction in
                if suppressed || !visible {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
            .background(WindowVisibilityProbe(visible: $visible))
    }
}

private struct WindowVisibilityProbe: NSViewRepresentable {
    @Binding var visible: Bool
    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.didChange = { visible = $0 }
        return probe
    }
    func updateNSView(_ view: Probe, context: Context) {}
    final class Probe: NSView {
        var didChange: ((Bool) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.willStartLiveResizeNotification,
                             NSWindow.didEndLiveResizeNotification] {
                    center.addObserver(self, selector: #selector(check), name: name, object: window)
                }
            }
            check()
        }
        @objc private func check() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                didChange?(window?.occlusionState.contains(.visible) == true && window?.inLiveResize == false)
            }
        }
    }
}

extension View {
    func windowMotionScope() -> some View { modifier(WindowMotionScope()) }
    func instrumentSurface(elevated: Bool = false, tint: Color? = nil, radius: CGFloat? = nil) -> some View {
        background(InstrumentSurface(elevated: elevated, tint: tint, radius: radius))
    }
}

private struct InstrumentSurface: View {
    let elevated: Bool
    let tint: Color?
    let radius: CGFloat?
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.visualEffectLevel) private var level
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.isWindowLiveResizing) private var resizing
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius ?? (elevated ? 16 : 12), style: .continuous)
        let accent = tint ?? .clear
        ZStack {
            shape.fill(InstrumentDesign.Palette.canvasRaised)
                .shadow(color: .black.opacity(elevated && level.usesShadows && !resizing ? (scheme == .dark ? 0.22 : 0.065) : 0), radius: 9, y: 4)
            if tint != nil && !opaque && !level.disablesMotion {
                shape.fill(LinearGradient(colors: [accent.opacity(scheme == .dark ? 0.15 : 0.082), .clear],
                                          startPoint: .topLeading, endPoint: .init(x: elevated ? 0.44 : 0.86, y: 0.85)))
            }
            shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.48 : 0.085), lineWidth: 0.8)
        }.accessibilityHidden(true).allowsHitTesting(false)
    }
}

/// Keep range animation local to the thumb. No inherited animation on the
/// chart domain, process table, or any of their accessibility elements.
struct SampleRangeControl: View {
    @Binding var selection: SampleRange
    var body: some View {
        PageSegments(title: "时间范围", selection: $selection, values: SampleRange.allCases) { $0.localizedTitle }
    }
}

/// Limit the animation transaction to the thumb and the segment labels. The
/// selection binding must reach the chart or query model immediately.
struct PageSegments<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let values: [Value]
    let label: (Value) -> String
    @Environment(\.instrumentReduceMotion) private var reduced
    @Environment(\.isEnabled) private var enabled
    @Namespace private var group
    @FocusState private var focus: Value?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        HStack(spacing: 0) {
            ForEach(values, id: \.self) { range in
                let selected = range == selection
                Button { choose(range) } label: {
                    Text(label(range)).font(.system(size: 12, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.74).padding(.horizontal, 8)
                        .foregroundStyle(selected ? InstrumentInk.accent : InstrumentInk.secondary)
                        .frame(maxWidth: .infinity, minHeight: 26).contentShape(Rectangle())
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(scheme == .dark ? InstrumentInk.selection : InstrumentDesign.Palette.canvasRaised)
                                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.09), lineWidth: 0.7))
                                    .shadow(color: .black.opacity(reduced ? 0 : 0.085), radius: 2, y: 1)
                                    .matchedGeometryEffect(id: "range", in: group)
                            }
                        }
                }
                .buttonStyle(SegmentPressStyle()).focusEffectDisabled().focused($focus, equals: range)
                .overlay(alignment: .bottom) {
                    if focus == range {
                        Capsule().fill(Color.accentColor).frame(width: 14, height: 2).allowsHitTesting(false)
                    }
                }
                .help(label(range))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onKeyPress(.leftArrow) { step(from: range, by: direction == .leftToRight ? -1 : 1) }
                .onKeyPress(.rightArrow) { step(from: range, by: direction == .leftToRight ? 1 : -1) }
            }
        }
        .padding(3).background(InstrumentInk.meter.opacity(0.13), in: RoundedRectangle(cornerRadius: 11))
        .fixedSize(horizontal: false, vertical: true).opacity(enabled ? 1 : 0.58)
        .animation(reduced ? nil : InstrumentDesign.Motion.selection, value: selection)
        .accessibilityElement(children: .contain).accessibilityLabel(L10n.text(title))
    }

    private func choose(_ value: Value) {
        if selection != value { selection = value }
    }

    private func step(from current: Value, by delta: Int) -> KeyPress.Result {
        guard let i = values.firstIndex(of: current), values.indices.contains(i + delta) else { return .ignored }
        let next = values[i + delta]
        choose(next)
        focus = next
        return .handled
    }
}

private struct SegmentPressStyle: ButtonStyle {
    @State private var hovered = false
    @Environment(\.instrumentReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(InstrumentInk.accent.opacity(configuration.isPressed ? 0.12 : hovered ? 0.055 : 0),
                        in: RoundedRectangle(cornerRadius: 8))
            .scaleEffect(configuration.isPressed && !reduced ? 0.97 : 1)
            .onHover { hovered = $0 }
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: hovered)
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: configuration.isPressed)
    }
}

struct SidebarItemStyle: ButtonStyle {
    var selected = false
    var indicator = true
    @State private var hover = false
    @Environment(\.instrumentReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(selected ? InstrumentInk.strong : Color.primary)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? InstrumentInk.selection : Color.primary.opacity(hover ? 0.05 : 0))
                    .overlay { if configuration.isPressed { RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.06)) } }
            }
            .overlay(alignment: .leading) {
                if selected && indicator { Capsule().fill(InstrumentInk.accent).frame(width: 3, height: 18) }
            }
            .onHover { hover = $0 }
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: hover)
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: selected)
    }
}

/// The host allocates a single line or one icon. Message length and count never participate in layout.
struct StatusNotice: View {
    struct Action {
        let title: String
        let perform: () -> Void
    }

    let messages: [String]
    var summary: String? = nil
    var showsCount = false
    var symbol = "exclamationmark.triangle.fill"
    var tint: Color = .orange
    var action: Action? = nil
    @State private var presented = false

    var body: some View {
        Color.clear
            .frame(width: summary == nil ? 24 : nil, height: 24)
            .accessibilityHidden(true)
            .overlay(alignment: .leading) {
                if !messages.isEmpty {
                    Button { presented.toggle() } label: {
                        ViewThatFits(in: .horizontal) {
                            if let summary {
                                HStack(spacing: 5) {
                                    icon
                                    Text(summary).font(.caption.weight(.medium))
                                    if showsCount, messages.count > 1 {
                                        Text(L10n.number(messages.count)).font(.caption2.bold().monospacedDigit())
                                            .padding(.horizontal, 4).background(tint.opacity(0.18), in: Capsule())
                                    }
                                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }.lineLimit(1).fixedSize().padding(.horizontal, 7)
                            }
                            icon.frame(width: 24)
                        }
                        .frame(minHeight: 22)
                        .background(tint.opacity(0.10), in: Capsule())
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(summary ?? L10n.text("状态"))
                    .accessibilityValue(messages.joined(separator: "\n"))
                    .help(messages.joined(separator: "\n"))
                    .popover(isPresented: $presented) { details }
                }
            }
            .onChange(of: messages.isEmpty) { _, empty in if empty { presented = false } }
    }

    private var icon: some View {
        Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(tint)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(L10n.text("状态")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { presented = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(AppIconButtonStyle(size: 22, isFramed: false))
                    .accessibilityLabel(L10n.text("关闭"))
            }
            ViewThatFits(in: .vertical) {
                lines.fixedSize(horizontal: false, vertical: true)
                ScrollView { lines }.frame(height: 252)
            }.frame(maxHeight: 252, alignment: .top)
            if let action {
                Button(action.title) {
                    presented = false
                    action.perform()
                }
            }
        }
        .lineLimit(nil).foregroundStyle(.primary)
        .padding(16).frame(width: 336).fixedSize(horizontal: false, vertical: true)
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(messages.enumerated()), id: \.offset) { index, message in
                if index > 0 { Divider() }
                Text(message).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
