import AppKit
import FindDiskKillerCore
import Observation
import SwiftUI

struct ProcessDetailPresentation: Identifiable {
    let process: ProcessActivity
    let updatesLive: Bool

    var id: ProcessActivity.ID { process.id }
}

@MainActor
@Observable
final class ProcessDetailWindowCoordinator {
    private var presentations: [ProcessActivity.ID: ProcessDetailPresentation] = [:]
    @ObservationIgnored private var activationTask: Task<Void, Never>?
    @ObservationIgnored private var requestedProcessID: ProcessActivity.ID?

    func present(_ presentation: ProcessDetailPresentation) {
        presentations[presentation.id] = presentation
        requestedProcessID = presentation.id
    }

    func presentation(for processID: ProcessActivity.ID) -> ProcessDetailPresentation? {
        presentations[processID]
    }

    func remove(_ processID: ProcessActivity.ID) {
        presentations.removeValue(forKey: processID)
    }

    func activate(_ presentation: ProcessDetailPresentation) {
        requestedProcessID = presentation.id
        activationTask?.cancel()
        activationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for delay in [0, 45, 110, 220] {
                if delay > 0 {
                    try? await Task.sleep(for: .milliseconds(delay))
                } else {
                    await Task.yield()
                }
                guard !Task.isCancelled, requestedProcessID == presentation.id else { return }
                promoteWindow(for: presentation)
            }
        }
    }

    func register(_ window: NSWindow, for processID: ProcessActivity.ID) {
        window.identifier = Self.windowIdentifier(for: processID)
        guard requestedProcessID == processID,
              let presentation = presentations[processID]
        else { return }
        promoteWindow(for: presentation)
    }

    private func promoteWindow(for presentation: ProcessDetailPresentation) {
        let identifier = Self.windowIdentifier(for: presentation.id)
        let window = NSApp.windows.first { $0.identifier == identifier }
            ?? NSApp.windows.first {
                $0.identifier?.rawValue != "main"
                    && $0.title == presentation.process.localizedDisplayName
            }
        guard let window else { return }
        window.level = .normal
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func windowIdentifier(
        for processID: ProcessActivity.ID
    ) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("process-detail-\(processID)")
    }
}

private enum OverviewMetric: String, CaseIterable, Identifiable {
    case disk = "磁盘 I/O"
    case cpu = "CPU"
    case network = "网络"
    case memory = "内存"

    var id: String { rawValue }
    var title: String { L10n.text(rawValue) }
    var glyph: InstrumentGlyph {
        switch self {
        case .cpu: .chip
        case .network: .transfer
        case .memory: .memory
        case .disk: .drive
        }
    }
    var tint: Color {
        switch self {
        case .cpu: InstrumentInk.accent
        case .network: InstrumentDesign.ColorRole.diskWrite
        case .memory: InstrumentDesign.ColorRole.memory
        case .disk: InstrumentInk.secondary
        }
    }
}

enum OverviewLayoutContract {
    static let metricColumnCount = 4
    static func columns(_ width: CGFloat) -> Int { width < 588 ? 2 : metricColumnCount }
    static func isStacked(_ width: CGFloat) -> Bool { width < 788 }
    static func additionalColumns(width: CGFloat, sortedBy key: ProcessSortKey) -> [ProcessSortKey] {
        if width >= 788 { return [.readCurrent, .cpuCurrent, .writeTotal] }
        if width >= 580 { return [.readCurrent, key == .writeTotal ? .writeTotal : .cpuCurrent] }
        return [key == .writeTotal || key == .cpuCurrent ? key : .readCurrent]
    }
    static let metricTileCount = 4
    static let applicationRowLimit = 12
    static let contentSpacing: CGFloat = 12
    static let pageBottomPadding: CGFloat = 24
    static let networkMetricBarCount = 18
}

struct NetworkBarSample: Equatable {
    let timestamp: Date
    let receive: Double?
    let send: Double?
}

struct NetworkBarBucket: Equatable {
    let receive: Double?
    let send: Double?
}

func networkBarBuckets(
    samples: [NetworkBarSample],
    endingAt end: Date,
    windowDuration: TimeInterval,
    bucketCount: Int
) -> [NetworkBarBucket] {
    let count = max(bucketCount, 1)
    let duration = max(windowDuration, 1)
    let start = end.addingTimeInterval(-duration)
    var buckets = Array(
        repeating: NetworkBarBucket(receive: nil, send: nil),
        count: count
    )

    for sample in samples {
        guard sample.timestamp >= start,
              sample.timestamp <= end
        else { continue }

        let progress = sample.timestamp.timeIntervalSince(start) / duration
        let index = min(count - 1, max(0, Int(progress * Double(count))))
        let current = buckets[index]
        buckets[index] = NetworkBarBucket(
            receive: maxFinite(current.receive, sample.receive),
            send: maxFinite(current.send, sample.send)
        )
    }

    return buckets
}

private func maxFinite(_ current: Double?, _ next: Double?) -> Double? {
    let values = [current, next].compactMap { value -> Double? in
        guard let value, value.isFinite else { return nil }
        return max(value, 0)
    }
    return values.max()
}

/// Outlives cached page eviction while a snapshot is paused.
@MainActor @Observable
final class DashboardState {
    private(set) var frozen: DashboardSnapshot?
    func pause(_ snapshot: DashboardSnapshot) { frozen = snapshot }
    func resume() { frozen = nil }
}

// Array storage is shared until the next sample. Keep the two collection clocks
// separate: process aggregation may still be completing for the host sample.
struct DashboardSnapshot: Sendable {
    let sample, processRevision, physicalCount, appCount, processCount: Int
    let time, processTime: Date?
    let range: SampleRange
    let processRange: SampleRange?
    let health: MonitorHealth
    let coverage: Double
    let read, write, cpu, receive, send: Double?
    let cores: [CPUCoreUsage]
    let memory: SystemMemorySnapshot?
    let volume: VolumeInfo?
    let points: [ThroughputPoint]
    let system: [SystemResourcePoint]
    let processes: [ProcessActivity]
    let layer: SystemLayerActivity?
    let writer: ProcessActivity?

    @MainActor init(_ store: MonitorStore) {
        sample = store.sampleRevision
        processRevision = store.processSummaryRevision
        time = store.lastUpdatedAt
        processTime = store.processSummaryDate
        range = store.selectedRange
        processRange = store.processSummaryRange
        health = store.health
        coverage = store.selectedCoverage
        read = store.isDiskAvailable ? store.currentReadRate : nil
        write = store.isDiskAvailable ? store.currentWriteRate : nil
        cpu = store.isSystemCPUAvailable ? store.currentCPUPercent : nil
        receive = store.isSystemNetworkAvailable ? store.currentNetworkReceiveRate : nil
        send = store.isSystemNetworkAvailable ? store.currentNetworkSendRate : nil
        cores = store.cpuCoreUsages
        memory = store.isSystemMemoryAvailable ? store.systemMemory : nil
        volume = store.volumes.first { $0.mountPath == "/" && $0.totalCapacity > 0 }
        physicalCount = store.disks.count { $0.isPhysical }
        points = store.points
        system = store.systemPoints
        processes = store.processes
        layer = store.systemLayerActivity
        writer = store.topWriter.flatMap { $0.currentWriteBytesPerSecond > 0 ? $0 : nil }
        appCount = store.activeApplicationCount
        processCount = store.visibleProcessCount
    }
}

struct OverviewView: View {
    let store: MonitorStore
    let state: DashboardState
    let navigation: AppNavigationCoordinator
    let processDetailWindows: ProcessDetailWindowCoordinator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let frozen = state.frozen
        let snapshot = frozen ?? DashboardSnapshot(store)
        DashboardLayout(snapshot: snapshot, range: Binding(
            get: { state.frozen?.range ?? store.selectedRange },
            set: { if state.frozen == nil { store.selectedRange = $0 } }
        ), paused: frozen != nil, toggle: {
            if frozen == nil { state.pause(snapshot) } else { state.resume() }
        }, navigate: { navigation.select(.monitoring($0)) }, inspect: { process in
            let detail = ProcessDetailPresentation(process: process, updatesLive: frozen == nil)
            processDetailWindows.present(detail)
            openWindow(id: "process-detail", value: process.id)
            processDetailWindows.activate(detail)
        })
    }
}

/// One immutable projection is reused through process/ranking updates and hover.
final class DiskWindow: Sendable {
    let raw: [ThroughputPoint]
    let plotted: [ThroughputPoint]
    let peak: Double?
    let sampleIndex: SampleTimeIndex
    let domain: ClosedRange<Date>
    let maximum: Double
    let range: SampleRange
    init(points: [ThroughputPoint], range: SampleRange) {
        self.range = range
        let end = points.last?.timestamp ?? .distantPast
        domain = end.addingTimeInterval(-range.seconds)...end
        raw = samplesInRange(points, range: range, timestamp: \.timestamp)
        sampleIndex = SampleTimeIndex(raw.map(\.timestamp))
        peak = raw.lazy.compactMap(\.writeBytesPerSecond).max()
        maximum = max(peak ?? 0, raw.lazy.compactMap(\.readBytesPerSecond).max() ?? 0)
        plotted = downsampledChartPoints(raw, segment: { $0.segment }) {
            [$0.readBytesPerSecond, $0.writeBytesPerSecond]
        }
    }
}

private func samplesInRange<T>(_ points: [T], range: SampleRange, timestamp: KeyPath<T, Date>) -> [T] {
    guard let end = points.last?[keyPath: timestamp] else { return [] }
    let start = end.addingTimeInterval(-range.seconds)
    return points.filter { (start...end).contains($0[keyPath: timestamp]) }
}

struct DiskWindowKey: Equatable {
    let sample: Int
    let range: SampleRange
}

struct LiveDiskWindow<Content: View>: View {
    let points: [ThroughputPoint]
    let key: DiskWindowKey
    @ViewBuilder let content: (DiskWindow?) -> Content
    @State private var window: DiskWindow?
    @Environment(\.isCachedPageActive) private var active

    var body: some View {
        // Keep the entire committed projection (including its domain) mounted while
        // preparing a new range. Empty samples denote a reset, never stale content.
        content(points.isEmpty && window?.raw.isEmpty == false ? nil : window)
            .task(id: active ? key : nil) {
                guard active else { return }
                let worker = Task.detached(priority: .userInitiated) { [points, key] in
                    DiskWindow(points: points, range: key.range)
                }
                let next = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { window = next }
            }
    }
}

private func dataValue(_ formatted: String?, _ size: CGFloat, color: Color = .primary) -> DataValue {
    guard let formatted else {
        return DataValue(value: L10n.text("采样缺口"), unit: nil, size: min(size, 15), color: .secondary, weight: .medium)
    }
    let parts = formatted.split(separator: " ", maxSplits: 1).map(String.init)
    return DataValue(value: parts.first ?? L10n.text("采样缺口"), unit: parts.count > 1 ? parts[1] : nil, size: size, color: color, weight: .semibold)
}

private struct MetricTileStyle: ButtonStyle {
    let tint: Color
    @State private var hover = false
    @Environment(\.instrumentReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                shape.fill(tint.opacity(configuration.isPressed ? 0.115 : hover ? 0.048 : 0))
                    .overlay(shape.strokeBorder(tint.opacity(hover ? 0.32 : 0), lineWidth: 1))
                    .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: hover)
                    .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: configuration.isPressed)
                    .allowsHitTesting(false)
            }
            .onHover { hover = $0 }
    }
}

private struct DashboardShape: View {
    var width: CGFloat?
    var height: CGFloat = 12
    var body: some View {
        RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.13))
            .frame(width: width, height: height).accessibilityHidden(true)
    }
}

struct DashboardLayout: View {
    let snapshot: DashboardSnapshot?
    @Binding var range: SampleRange
    var paused = false
    var toggle: () -> Void = {}
    var navigate: (AppSection) -> Void = { _ in }
    var inspect: (ProcessActivity) -> Void = { _ in }
    @Environment(\.instrumentReduceMotion) private var reduced
    @State private var detail: OverviewMetric?
    @State private var explainLayer = false

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let compact = OverviewLayoutContract.isStacked(width)
            let short = proxy.size.height <= 640
            let columns = OverviewLayoutContract.columns(width)
            let inline = short && columns == 2
            let chartHeight: CGFloat = short ? (compact ? 102 : 124) : 164
            VStack(spacing: 0) {
                header(compact: compact).pageHeaderInsets()
                ScrollView {
                    VStack(spacing: inline ? 8 : OverviewLayoutContract.contentSpacing) {
                        VStack(spacing: 0) {
                            LiveDiskWindow(points: snapshot?.points ?? [], key: .init(sample: snapshot?.sample ?? 0, range: range)) { window in
                                let layout = compact ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 30))
                                layout {
                                    summary(window, width: width, compact: compact)
                                        .frame(maxHeight: .infinity)
                                        .background {
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .fill(InstrumentInk.positive.opacity(0.065))
                                                .padding(.horizontal, compact ? -6 : -10)
                                                .padding(.vertical, short ? -4 : -8)
                                        }
                                    trend(window, height: chartHeight)
                                        .padding(.top, compact ? 10 : 0)
                                }
                                .frame(height: chartHeight + 28 + (compact ? 92 : 0))
                                .padding(.vertical, short ? 12 : 18).padding(.horizontal, compact ? 14 : 20)
                            }
                            Divider()
                            writerRow(compact: compact)
                        }
                        .instrumentSurface(elevated: true, tint: InstrumentDesign.ColorRole.diskWrite)
                        Grid(horizontalSpacing: compact ? 8 : 12, verticalSpacing: 6) {
                            ForEach(0..<(4 / columns), id: \.self) { row in
                                GridRow {
                                    ForEach(0..<columns, id: \.self) { column in
                                        metric(OverviewMetric.allCases[(row * columns + column + 1) % 4],
                                               compact: width < 900, inline: inline, showGraph: !compact || columns == 2 && !inline)
                                            .frame(height: inline ? 40 : short ? 66 : 80)
                                            .instrumentSurface(tint: OverviewMetric.allCases[(row * columns + column + 1) % 4].tint)
                                    }
                                }
                            }
                        }
                        CompactApplications(snapshot: snapshot, paused: paused, width: width, showAll: { navigate(.processes) }, inspect: inspect)
                            .equatable()
                            .instrumentSurface()
                    }
                    .padding(.horizontal, InstrumentDesign.Spacing.page)
                    .padding(.bottom, OverviewLayoutContract.pageBottomPadding)
                }
            }
        }
    }

    private func header(compact: Bool) -> some View {
        InstrumentPageHeaderResponsiveLayout {
            HStack(spacing: 10) {
                InstrumentPageTitle("现在")
                ZStack(alignment: .leading) {
                    // Reserve the warning's natural width even while the status is loading.
                    status(.elevated(duration: 0)).padding(.horizontal, 9).frame(height: 24).hidden().accessibilityHidden(true)
                    if let snapshot {
                        if paused, let time = snapshot.time {
                            Label { Text(L10n.date(time, date: .omitted, time: .standard)) } icon: { Image(systemName: "pause.circle.fill") }
                                .foregroundStyle(InstrumentInk.caution).help(L10n.date(time, date: .abbreviated, time: .standard))
                        } else {
                            status(snapshot.health).padding(.horizontal, 9).frame(height: 24)
                                .background(statusTint(snapshot.health).opacity(0.09), in: Capsule())
                        }
                    } else { DashboardShape(width: 72) }
                }.font(.subheadline.weight(.medium))
            }
            HStack(spacing: 12) {
                SampleRangeControl(selection: $range)
                    .frame(width: compact ? 212 : 242).disabled(paused)
                let label = L10n.text(paused ? "返回实时" : "暂停实时跟随")
                Button(action: toggle) {
                    (paused ? InstrumentGlyph.play : .pause).label(label, size: 14)
                        .labelStyle(DashboardLabelStyle(iconOnly: compact))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(paused ? InstrumentInk.onPrimary : InstrumentInk.strong)
                        .padding(.horizontal, 12).frame(height: 32)
                        .background(paused ? InstrumentInk.primaryButton : InstrumentDesign.Palette.canvasRaised, in: RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(SidebarItemStyle()).disabled(snapshot?.time == nil || snapshot?.health == .stopped)
                    .help(label).accessibilityLabel(label).accessibilityIdentifier("dashboard.follow")
                    .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: paused)
            }
        }.lineLimit(1)
    }

    private func statusTint(_ health: MonitorHealth) -> Color {
        switch health {
        case .normal: InstrumentDesign.ColorRole.diskWrite
        case .unavailable: .red
        case .elevated: InstrumentInk.caution
        default: .secondary
        }
    }

    @ViewBuilder private func status(_ health: MonitorHealth) -> some View {
        switch health {
        case .normal: InstrumentGlyph.activity.label(L10n.text("实时监测")).foregroundStyle(InstrumentDesign.ColorRole.diskWrite)
        case .starting: Text(L10n.text("正在建立采样")).foregroundStyle(.secondary)
        case .stopped: Text(L10n.text("采集已停止")).foregroundStyle(.secondary)
        case .elevated: Label(L10n.text("发现持续磁盘活动"), systemImage: "exclamationmark.triangle").foregroundStyle(InstrumentInk.caution)
        case .unavailable: Label(L10n.text("采集需要处理"), systemImage: "exclamationmark.circle").foregroundStyle(.red)
        }
    }

    private func summary(_ window: DiskWindow?, width: CGFloat, compact: Bool) -> some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 15))
        return layout {
            VStack(alignment: .leading, spacing: 5) {
                InstrumentGlyph.write.label(L10n.text("磁盘写入 · 最近 5 秒"))
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(InstrumentDesign.ColorRole.diskWrite)
                    .lineLimit(1).minimumScaleFactor(0.77)
                if let snapshot {
                    dataValue(snapshot.write.map(ByteRateFormatter.rate), width >= 900 ? 48 : 36)
                        .frame(height: width >= 900 ? 56 : 43, alignment: .leading)
                }
                else { DashboardShape(width: 134, height: width >= 900 ? 56 : 43) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: compact ? 6 : 9) {
                pair("读取 · 5 秒", .read, snapshot?.read.map(ByteRateFormatter.rate))
                pair("区间写入峰值", .history, window?.peak.map(ByteRateFormatter.rate))
                pair("物理设备", .drive, snapshot.map { L10n.number($0.physicalCount) })
            }.frame(maxWidth: .infinity)
        }.frame(width: compact ? nil : width >= 900 ? min(width * 0.21, 278) : 184)
    }

    private func pair(_ key: String, _ glyph: InstrumentGlyph, _ value: String?) -> some View {
        HStack(spacing: 7) {
            glyph.icon(14).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(L10n.text(key)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if snapshot == nil { DashboardShape(width: 50) }
            else { Text(value ?? L10n.text("缺口")).fontWeight(.medium).monospacedDigit().fixedSize() }
        }.font(.subheadline).lineLimit(1).minimumScaleFactor(0.8)
    }

    private func trend(_ window: DiskWindow?, height: CGFloat) -> some View {
        VStack(spacing: 8) {
            HStack {
                InstrumentGlyph.activity.icon(16, weight: 2).foregroundStyle(InstrumentInk.positive)
                Text(L10n.text("磁盘吞吐趋势")).font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                DiskLineLegend()
            }
            if let window, snapshot != nil {
                MonitorChart(window: window, height: height, warningThreshold: MonitorStore.elevatedDeviceWriteRate).equatable()
            } else { DashboardShape(height: height) }
        }.frame(maxWidth: .infinity)
    }

    @ViewBuilder private func writerRow(compact: Bool) -> some View {
        if let writer = snapshot?.writer {
            Button { inspect(writer) } label: {
                HStack(spacing: 10) {
                    Text(L10n.text("写入最高")).font(.caption.weight(.semibold))
                        .foregroundStyle(InstrumentDesign.ColorRole.diskWrite)
                        .padding(.horizontal, 8).frame(height: 22)
                        .background(InstrumentDesign.ColorRole.diskWrite.opacity(0.095), in: Capsule())
                    ProcessIcon(process: writer, size: 24).equatable()
                    Text(writer.localizedDisplayName).fontWeight(.semibold).truncationMode(.middle)
                    Text(ByteRateFormatter.rate(writer.currentWriteBytesPerSecond)).fontWeight(.semibold).monospacedDigit().fixedSize()
                    if !compact { Text(L10n.text("全盘 I/O 合计")).foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                    if let time = snapshot?.processTime { Text(L10n.date(time, date: .omitted, time: .standard)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                    HStack(spacing: 6) {
                        if !compact { Text(L10n.text("查看应用详情")) }
                        Image(systemName: "arrow.up.right")
                    }.font(.subheadline.weight(.medium)).foregroundStyle(InstrumentInk.accent)
                }.lineLimit(1).padding(.horizontal, 18).frame(height: 48).contentShape(Rectangle())
            }.buttonStyle(SidebarItemStyle()).accessibilityIdentifier("dashboard.writer")
        } else {
            HStack {
                if let snapshot {
                    if let layer = snapshot.layer, (layer.currentWriteBytesPerSecond ?? 0) > 0 {
                        Button(L10n.text("macOS 与存储层")) { explainLayer = true }.buttonStyle(.link)
                            .popover(isPresented: $explainLayer) { SystemLayerExplanationView() }
                    } else { Text(L10n.text(snapshot.processTime == nil ? "正在建立应用基线" : "暂无可归因的应用写入")).foregroundStyle(.secondary) }
                } else { DashboardShape(width: 240, height: 18) }
                Spacer()
            }.padding(.horizontal, 18).frame(height: 48)
        }
    }

    private func metric(_ kind: OverviewMetric, compact: Bool, inline: Bool, showGraph: Bool) -> some View {
        let title: String
        let value: String?
        switch kind {
        case .cpu:
            title = "CPU · 5 秒"
            value = snapshot?.cpu.map(PercentFormatter.cpu)
        case .network:
            title = "网络 · 最近 5 秒"
            value = snapshot?.receive.map { ByteRateFormatter.rate($0 + (snapshot?.send ?? 0)) }
        case .memory:
            title = "已用内存"
            value = snapshot?.memory.map { ByteRateFormatter.bytes($0.usedBytes) }
        case .disk:
            title = "系统卷已用"
            value = snapshot?.volume.map { PercentFormatter.cpu($0.usedFraction * 100) }
        }
        return Button {
            if kind == .disk { navigate(.disks) } else { detail = kind }
        } label: {
            let layout = inline ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            HStack(spacing: 6) {
                layout {
                    HStack(spacing: 5) {
                        kind.glyph.icon(15, weight: 1.9).foregroundStyle(kind.tint)
                            .frame(width: inline ? 16 : 22, height: inline ? 16 : 22)
                            .background(kind.tint.opacity(inline ? 0 : 0.095), in: RoundedRectangle(cornerRadius: 7))
                            .accessibilityHidden(true)
                        Text(L10n.text(title)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
                    }.font(.system(size: 12, weight: .medium))
                    if inline { Spacer(minLength: 0) }
                    if snapshot != nil { dataValue(value, inline ? 16 : compact ? 19 : 23) }
                    else { DashboardShape(width: 64, height: 24) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if showGraph, let snapshot, value != nil {
                    Group {
                        switch kind {
                        case .cpu: CPUCoreEnergyBars(cores: snapshot.cores)
                        case .network: NetworkHistory(snapshot: snapshot)
                        case .memory: MemoryDonut(used: snapshot.memory?.usedBytes ?? 0, total: snapshot.memory?.totalBytes ?? 0)
                        case .disk: MemoryDonut(used: UInt64(max(0, (snapshot.volume?.totalCapacity ?? 0) - (snapshot.volume?.availableCapacity ?? 0))),
                                               total: UInt64(snapshot.volume?.totalCapacity ?? 0), color: kind.tint)
                        }
                    }.frame(width: compact ? 30 : (kind == .cpu || kind == .network ? 62 : 40), height: compact ? 28 : 40)
                        .accessibilityHidden(true)
                }
            }.padding(.horizontal, compact ? 12 : 18).frame(maxHeight: .infinity).contentShape(Rectangle())
        }.buttonStyle(MetricTileStyle(tint: kind.tint)).accessibilityIdentifier("dashboard.\(kind.id)")
            .popover(isPresented: Binding(get: { detail == kind }, set: { if !$0 { detail = nil } })) {
                if let snapshot { DashboardMetricDetail(snapshot: snapshot, kind: kind) }
            }
    }
}

private struct DashboardLabelStyle: LabelStyle {
    let iconOnly: Bool
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon; if !iconOnly { configuration.title } }
    }
}

private struct NetworkHistory: View {
    let snapshot: DashboardSnapshot
    @State private var buckets: [NetworkBarBucket] = []
    @Environment(\.isCachedPageActive) private var active
    var body: some View {
        // The small network meter summarizes recent activity. Changing the disk
        // horizon must not compress it into one bucket or restart its animation.
        let key = snapshot.sample
        BidirectionalNetworkBars(receive: buckets.map(\.receive), send: buckets.map(\.send),
                                 capacity: OverviewLayoutContract.networkMetricBarCount)
            .task(id: active ? key : nil) {
                guard active else { return }
                let worker = Task.detached(priority: .utility) { [snapshot] in Self.project(snapshot) }
                let next = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                if !Task.isCancelled { buckets = next }
            }
    }
    nonisolated static func project(_ snapshot: DashboardSnapshot) -> [NetworkBarBucket] {
        let samples = snapshot.system.suffix(Int(SampleRange.minute.seconds) + 1).map {
            NetworkBarSample(timestamp: $0.timestamp, receive: $0.networkReceiveBytesPerSecond, send: $0.networkSendBytesPerSecond)
        }
        return networkBarBuckets(samples: samples, endingAt: samples.last?.timestamp ?? .distantPast,
                                        windowDuration: SampleRange.minute.seconds, bucketCount: OverviewLayoutContract.networkMetricBarCount)
    }
}

private struct DashboardMetricDetail: View {
    let snapshot: DashboardSnapshot
    let kind: OverviewMetric
    @State private var points: [SystemResourcePoint] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(kind.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(snapshot.range.localizedTitle).foregroundStyle(.secondary)
            }
            switch kind {
            case .cpu:
                CPUCoreEnergyBars(cores: snapshot.cores).frame(height: 52)
                SystemCPUChart(points: points, height: 190, windowDuration: snapshot.range.seconds)
            case .network:
                if let receive = snapshot.receive, let send = snapshot.send {
                    Text(L10n.format("网络当前下载 %@，上传 %@", ByteRateFormatter.rate(receive), ByteRateFormatter.rate(send)))
                }
                SystemNetworkChart(points: points, height: 190, windowDuration: snapshot.range.seconds)
            case .memory:
                if let memory = snapshot.memory {
                    HStack {
                        ForEach(Array([("已用", memory.usedBytes), ("缓存", memory.cachedBytes), ("可用", memory.availableBytes),
                                       ("压缩", memory.compressedBytes)].enumerated()), id: \.offset) { _, item in
                            VStack { Text(L10n.text(item.0)).foregroundStyle(.secondary); Text(ByteRateFormatter.bytes(item.1)) }
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                SystemMemoryChart(points: points, height: 190, windowDuration: snapshot.range.seconds)
            case .disk: EmptyView()
            }
        }.padding(20).frame(width: 480)
            .task(id: DiskWindowKey(sample: snapshot.sample, range: snapshot.range)) {
                let worker = Task.detached { [snapshot] in
                    let raw = samplesInRange(snapshot.system, range: snapshot.range, timestamp: \.timestamp)
                    return downsampledChartPoints(raw, segment: { point in
                        switch kind {
                        case .cpu: point.cpuSegment
                        case .network: point.networkSegment
                        default: point.memorySegment
                        }
                    }) { point in
                        switch kind {
                        case .cpu: [point.cpuPercent]
                        case .network: [point.networkReceiveBytesPerSecond, point.networkSendBytesPerSecond]
                        default: [point.memoryUsedBytes.map { Double($0) }, point.memoryCompressedBytes.map { Double($0) }]
                        }
                    }
                }
                let next = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                if !Task.isCancelled { points = next }
            }
    }
}

private struct CompactApplications: View, Equatable {
    // The process stream commits independently from the chart and system metrics.
    // Preserve the list while only those other streams are changing.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.width == rhs.width && lhs.paused == rhs.paused
            && lhs.snapshot?.processRevision == rhs.snapshot?.processRevision
            && lhs.snapshot?.processRange == rhs.snapshot?.processRange
            && lhs.snapshot?.coverage == rhs.snapshot?.coverage
            && lhs.snapshot?.appCount == rhs.snapshot?.appCount
            && lhs.snapshot?.processCount == rhs.snapshot?.processCount
            && lhs.snapshot?.health == rhs.snapshot?.health
    }

    let snapshot: DashboardSnapshot?
    let paused: Bool
    let width: CGFloat
    let showAll: () -> Void
    let inspect: (ProcessActivity) -> Void
    @State private var rows: [ActiveAppRow] = []
    @State private var revision: Int?
    @State private var sort = ProcessTableSortRevision(key: .writeCurrent, ascending: false)
    @State private var explaining = false
    @State private var hovering = false
    @Environment(\.isCachedPageActive) private var active
    private var wide: Bool { width >= 788 }
    private var column: CGFloat { wide ? 112 : 94 }
    private var additionalColumns: [ProcessSortKey] {
        OverviewLayoutContract.additionalColumns(width: width, sortedBy: sort.key)
    }
    private var queryKey: ProcessQueryKey {
        let current = snapshot?.processRevision ?? 0
        let sample = hovering && !paused ? revision ?? current : current
        return ProcessQueryKey(revision: .init(sample: sample), sort: sort, active: active)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(L10n.text("正在活动的应用")).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if let snapshot {
                    Text(L10n.format("%d 个应用 · %d 个进程", snapshot.appCount, snapshot.processCount)).foregroundStyle(.secondary)
                    if wide, let period = snapshot.processRange {
                        HStack(spacing: 6) {
                            Text(period.localizedTitle)
                            Text(L10n.format("已观测 %@", L10n.coverage(snapshot.coverage)))
                        }.foregroundStyle(.secondary).font(.caption).monospacedDigit()
                            .padding(.horizontal, 8).frame(height: 21).background(.secondary.opacity(0.07), in: Capsule())
                    }
                    if hovering && !paused && revision != snapshot.processRevision { Text(L10n.text("有更新")).foregroundStyle(InstrumentInk.accent) }
                }
                Spacer(minLength: 0)
                if !wide {
                    Menu {
                        sortAction("应用", .name)
                        sortAction("当前写入", .writeCurrent)
                        sortAction("当前读取", .readCurrent)
                        sortAction("CPU", .cpuCurrent)
                        sortAction("累计写入", .writeTotal)
                    } label: { Label(L10n.text("排序方式"), systemImage: "arrow.up.arrow.down") }
                        .menuStyle(.borderlessButton).labelStyle(.iconOnly).fixedSize().help(L10n.text("排序方式"))
                }
                Button(action: showAll) { HStack { Text(L10n.text("全部应用")); Image(systemName: "chevron.right") } }
                    .buttonStyle(.plain).foregroundStyle(InstrumentInk.accent)
            }.font(.subheadline).lineLimit(1).padding(.horizontal, 18).frame(height: 46)
            HStack(spacing: 12) {
                heading("应用", .name).frame(maxWidth: .infinity, alignment: .leading)
                heading("当前写入", .writeCurrent).frame(width: column, alignment: .trailing)
                if additionalColumns.contains(.readCurrent) { heading("当前读取", .readCurrent).frame(width: column, alignment: .trailing) }
                if additionalColumns.contains(.cpuCurrent) { heading("CPU", .cpuCurrent).frame(width: 76, alignment: .trailing) }
                if additionalColumns.contains(.writeTotal) { heading("累计写入", .writeTotal).frame(width: column, alignment: .trailing) }
                Color.clear.frame(width: 10)
            }.font(.caption.weight(.medium)).padding(.horizontal, 18).frame(height: 32).background(Color.primary.opacity(0.032))
            Group {
                if snapshot == nil || revision == nil || snapshot?.health == .starting && rows.isEmpty {
                    ForEach(0..<OverviewLayoutContract.applicationRowLimit, id: \.self) { _ in row(nil, maximum: 0) }
                } else if rows.isEmpty {
                    Text(L10n.text(snapshot?.processTime == nil ? "正在建立应用基线" : "暂无活动的应用")).frame(height: 88)
                } else {
                    let maximum = rows.compactMap { $0.metric(for: .writeCurrent) }.max() ?? 0
                    ForEach(rows) { item in row(item, maximum: maximum) }
                }
            }
        }
        .onHover { hovering = $0 }
        .popover(isPresented: $explaining) { SystemLayerExplanationView() }
        .task(id: queryKey) {
            guard let snapshot, active else { return }
            let worker = Task.detached(priority: .userInitiated) { [sort] in
                let apps = snapshot.processes.filter { $0.memberCount > 0 }
                return ProcessTable.visibleRows(ProcessTable.rows(from: apps, systemLayerActivity: snapshot.layer),
                                                limit: OverviewLayoutContract.applicationRowLimit, sortKey: sort.key, ascending: sort.ascending)
            }
            let next = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled { rows = next; revision = snapshot.processRevision }
        }
    }

    private func heading(_ title: String, _ key: ProcessSortKey) -> some View {
        sortAction(title, key).buttonStyle(.plain)
    }

    private func sortAction(_ title: String, _ key: ProcessSortKey) -> some View {
        Button {
            sort = .init(key: key, ascending: sort.key == key ? !sort.ascending : key == .name)
        } label: {
            HStack(spacing: 3) {
                Text(L10n.text(title)).lineLimit(1)
                if sort.key == key { Image(systemName: sort.ascending ? "arrow.up" : "arrow.down") }
            }
        }
    }

    private func row(_ item: ActiveAppRow?, maximum: Double) -> some View {
        Button {
            if case let .process(process) = item { inspect(process) } else { explaining = true }
        } label: {
            HStack(spacing: 12) {
                if let item {
                    if case let .process(process) = item { ProcessIcon(process: process, size: 23).equatable() }
                    else { InstrumentGlyph.drive.icon(18).frame(width: 23) }
                    Text(item.displayName).fontWeight(.medium).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                    if width >= 930 {
                        GeometryReader { proxy in
                            Capsule().fill(.secondary.opacity(0.12)).overlay(alignment: .leading) {
                                Capsule().fill(InstrumentDesign.ColorRole.diskWrite.gradient)
                                    .frame(width: maximum > 0 ? proxy.size.width * (item.metric(for: .writeCurrent) ?? 0) / maximum : 0)
                            }
                        }.frame(width: min(154, width * 0.13), height: 5).accessibilityHidden(true)
                    }
                } else { DashboardShape() }
                cell(item?.metric(for: .writeCurrent).map(ByteRateFormatter.rate), column, item == nil)
                if additionalColumns.contains(.readCurrent) { cell(item?.metric(for: .readCurrent).map(ByteRateFormatter.rate), column, item == nil) }
                if additionalColumns.contains(.cpuCurrent) { cell(item?.metric(for: .cpuCurrent).map(PercentFormatter.cpu), 76, item == nil) }
                if additionalColumns.contains(.writeTotal) { cell(item?.writtenBytes.map(ByteRateFormatter.bytes), column, item == nil) }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).frame(width: 10).opacity(item == nil ? 0 : 1)
            }.monospacedDigit().lineLimit(1).padding(.horizontal, 18).frame(height: 44).contentShape(Rectangle())
        }.buttonStyle(SidebarItemStyle()).overlay(alignment: .bottom) { Divider().opacity(0.42).padding(.leading, 54) }
            .disabled(item == nil).accessibilityHidden(item == nil)
    }

    private func cell(_ text: String?, _ width: CGFloat, _ loading: Bool) -> some View {
        Group {
            if loading { DashboardShape(width: 58) } else if let text { Text(text).minimumScaleFactor(0.8) }
            else { Text(verbatim: "—").foregroundStyle(.tertiary).accessibilityLabel(L10n.text("缺口")).help(L10n.text("缺口")) }
        }.frame(width: width, alignment: .trailing)
    }
}

private struct DiskLineLegend: View {
    var body: some View {
        HStack(spacing: 10) {
            item("读取", color: InstrumentDesign.ColorRole.diskRead, dash: [4, 3])
            item("写入", color: InstrumentDesign.ColorRole.diskWrite, dash: [])
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("读取虚线、写入实线"))
    }

    private func item(_ title: String, color: Color, dash: [CGFloat]) -> some View {
        HStack(spacing: 4) {
            Canvas { context, size in
                var path = Path()
                path.move(to: CGPoint(x: 0, y: size.height / 2))
                path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                context.stroke(
                    path,
                    with: .color(color),
                    style: StrokeStyle(lineWidth: 1.7, lineCap: .round, dash: dash)
                )
            }
            .frame(width: 24, height: 8)
            .accessibilityHidden(true)

            Text(L10n.text(title))
                .lineLimit(1)
        }
    }
}

struct ProcessHoverPresentation {
    let process: ProcessActivity
}

@MainActor
@Observable
final class ProcessHoverCoordinator {
    var presentation: ProcessHoverPresentation?
    var frozenProcesses: [ProcessActivity]?
    var frozenSystemLayerActivity: SystemLayerActivity?
    private(set) var interaction = ProcessHoverInteractionState()

    @ObservationIgnored private var pendingShowTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDismissTask: Task<Void, Never>?
    @ObservationIgnored private var pendingScrollEndTask: Task<Void, Never>?
    @ObservationIgnored private(set) var isScrolling = false

    var activeProcessID: ProcessActivity.ID? {
        interaction.activeProcessID
    }

    func tableHoverChanged(
        _ isHovered: Bool,
        processes: [ProcessActivity],
        systemLayerActivity: SystemLayerActivity?
    ) {
        if isHovered {
            if frozenProcesses == nil {
                frozenProcesses = processes
                frozenSystemLayerActivity = systemLayerActivity
            }
        } else if let activeProcessID {
            endHover(for: activeProcessID)
        } else if presentation == nil {
            frozenProcesses = nil
            frozenSystemLayerActivity = nil
        }
    }

    func enterOrMove(
        process: ProcessActivity,
        processes: [ProcessActivity]
    ) {
        guard !isScrolling else { return }
        if interaction.suppressedProcessID == process.id { return }
        if interaction.activeProcessID == process.id { return }
        if frozenProcesses == nil {
            frozenProcesses = processes
        }

        switch interaction.enter(process.id) {
        case .suppressed:
            return
        case .stayed:
            return
        case let .changed(generation):
            cancelTasks()
            presentation = nil
            pendingShowTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled, let self else { return }
                guard self.interaction.publish(
                    processID: process.id,
                    generation: generation
                ) else { return }
                self.presentation = ProcessHoverPresentation(process: process)
            }
        }
    }

    func endHover(for processID: ProcessActivity.ID) {
        guard !isScrolling else { return }
        switch interaction.end(processID) {
        case .ignored, .suppressionCleared:
            return
        case let .scheduleDismiss(generation):
            pendingShowTask?.cancel()
            pendingShowTask = nil
            pendingDismissTask?.cancel()
            pendingDismissTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, let self,
                      self.interaction.dismissIfIdle(generation: generation)
                else { return }
                self.presentation = nil
                self.frozenProcesses = nil
                self.frozenSystemLayerActivity = nil
            }
        }
    }

    func suppressUntilExit(_ processID: ProcessActivity.ID) {
        cancelTasks()
        interaction.suppressUntilExit(processID)
        presentation = nil
        frozenProcesses = nil
        frozenSystemLayerActivity = nil
    }

    func clearForSelection() {
        cancelTasks()
        interaction.clearForSelection()
        presentation = nil
        frozenProcesses = nil
        frozenSystemLayerActivity = nil
    }

    func popoverDismissed(for processID: ProcessActivity.ID) {
        guard presentation?.process.id == processID else { return }
        presentation = nil
    }

    func reset() {
        pendingScrollEndTask?.cancel()
        pendingScrollEndTask = nil
        isScrolling = false
        clearForSelection()
    }

    func scrollingStarted() {
        pendingScrollEndTask?.cancel()
        pendingScrollEndTask = nil
        guard !isScrolling else { return }
        isScrolling = true
        cancelTasks()
        interaction.clearForSelection()
        presentation = nil
    }

    func scrollingEnded() {
        pendingScrollEndTask?.cancel()
        pendingScrollEndTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.isScrolling = false
            self.pendingScrollEndTask = nil
        }
    }

    private func cancelTasks() {
        pendingShowTask?.cancel()
        pendingShowTask = nil
        pendingDismissTask?.cancel()
        pendingDismissTask = nil
    }
}

enum ProcessTableLayoutContract {
    static let headerHeight: CGFloat = 34
    static let rowHeight: CGFloat = 56
    static func loadingRowCount(pageSize: Int, knownCount: Int) -> Int {
        knownCount > 0 ? min(knownCount, pageSize) : pageSize
    }
}

struct ProcessTableRevision: Equatable {
    var sample = 0
    var query = ""
}

struct ProcessTablePage {
    let rows: [ActiveAppRow]
    let pageIndex: Int
    let totalPages: Int
}

struct ProcessRowPresentation {
    let process: ProcessActivity
    let displayName: String
    let subtitle: String
    let cpu: String
    let totalWrite: String
    let currentWrite: String
    let peakWrite: String
    let networkDownload: String
    let networkUpload: String
    let accessibilityValue: String
}

struct SystemLayerRowPresentation {
    let activity: SystemLayerActivity
    let displayName: String
    let subtitle: String
    let cpu: String?
    let totalWrite: String?
    let currentWrite: String?
    let peakWrite: String?
    let networkDownload: String?
    let networkUpload: String?
    let accessibilityValue: String
}

enum ProcessTableRowPresentation: Identifiable {
    case process(ProcessRowPresentation)
    case systemLayer(SystemLayerRowPresentation)

    var id: String {
        switch self {
        case let .process(value): value.process.id
        case let .systemLayer(value): value.activity.id
        }
    }
}

private struct ProcessQueryKey: Equatable {
    let revision: ProcessTableRevision
    let sort: ProcessTableSortRevision
    let active: Bool
}

private struct ProcessTableSortRevision: Equatable {
    let key: ProcessSortKey
    let ascending: Bool
}

struct ProcessTable: View {
    static let defaultSortKey: ProcessSortKey = .writeCurrent
    static let defaultSortAscending = false
    static let appsPageSize = 20
    private static let topAnchorID = "process-table-top"
    private let missingMetricLabel = L10n.text("缺口")

    let processes: [ProcessActivity]
    var systemLayerActivity: SystemLayerActivity?
    let contentRevision: ProcessTableRevision
    let selectedProcessID: ProcessActivity.ID?
    let focusTableRequest: Int
    var limit: Int? = nil
    var pageSize: Int? = nil
    let hoverCoordinator: ProcessHoverCoordinator
    let onSelect: (ProcessActivity) -> Void
    var isLoading = false
    let loadingCount: Int
    var emptyStateTitle: String?
    var emptyStateSymbol = "waveform.path.ecg"
    @Environment(\.isWindowLiveResizing) private var isWindowLiveResizing
    @State private var sortKey: ProcessSortKey = Self.defaultSortKey
    @State private var ascending = Self.defaultSortAscending
    @State private var columnWidths = ProcessColumnWidths.load()
    @State private var viewport = ProcessTableViewportWidthCoalescer()
    @State private var isSystemLayerExplanationPresented = false
    @State private var cachedVisibleRows: [ProcessTableRowPresentation] = []
    @State private var pageIndex = 0
    @State private var totalPages = 1
    @State private var sortedRows: [ActiveAppRow] = []
    @State private var submitted: ProcessQueryKey?
    @State private var committed: ProcessQueryKey?
    @State private var queryTask: Task<Void, Never>?
    @State private var showQueryProgress = false
    @Environment(\.instrumentReduceMotion) private var reduced
    @State private var pagePeak: Double = 0
    @State private var keyboardID: String?
    @FocusState private var tableFocused: Bool
    @Environment(\.isCachedPageActive) private var pageActive

    init(
        processes: [ProcessActivity],
        systemLayerActivity: SystemLayerActivity? = nil,
        contentRevision: ProcessTableRevision = ProcessTableRevision(),
        selectedProcessID: ProcessActivity.ID?,
        focusTableRequest: Int = 0,
        limit: Int? = nil,
        pageSize: Int? = nil,
        hoverCoordinator: ProcessHoverCoordinator,
        onSelect: @escaping (ProcessActivity) -> Void,
        isLoading: Bool = false,
        loadingCount: Int = 0,
        emptyStateTitle: String? = nil,
        emptyStateSymbol: String = "waveform.path.ecg"
    ) {
        self.processes = processes
        self.systemLayerActivity = systemLayerActivity
        self.contentRevision = contentRevision
        self.selectedProcessID = selectedProcessID
        self.focusTableRequest = focusTableRequest
        self.limit = limit
        self.pageSize = pageSize
        self.hoverCoordinator = hoverCoordinator
        self.onSelect = onSelect
        self.isLoading = isLoading
        self.loadingCount = loadingCount
        self.emptyStateTitle = emptyStateTitle
        self.emptyStateSymbol = emptyStateSymbol
    }

    var body: some View {
        // Resolve both live rows and placeholders against the page proposal. The
        // scroll document may be wider and must never determine its own viewport.
        GeometryReader { geometry in
            let width = geometry.size.width
            let style = NSScroller.preferredScrollerStyle
            let gutter = style == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: style) : 0
            let available = max(0, width - gutter)
            let fitted = isWindowLiveResizing ? viewport.lastReportedWidth ?? available : available
            table(availableTableWidth: fitted)
                .frame(width: width, height: geometry.size.height, alignment: .topLeading)
                .onChange(of: available, initial: true) { _, value in
                    _ = viewport.reportableWidth(value, isWindowLiveResizing: isWindowLiveResizing)
                }
                .onChange(of: isWindowLiveResizing) { _, resizing in
                    if !resizing { _ = viewport.reportableWidth(available, isWindowLiveResizing: false, force: true) }
                }
        }
    }

    private func table(availableTableWidth: CGFloat) -> some View {
        // Leave room for pixel rounding of independent column and handle frames.
        let displayedColumnWidths = columnWidths.adapted(to: floor(availableTableWidth) - 1)

        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                // Keep both axes installed across the breakpoint. Changing axes on
                // a mounted ScrollView can leave the native scroller disabled.
                ScrollView([.horizontal, .vertical]) {
                    VStack(spacing: 0) {
                        processColumns(widths: displayedColumnWidths, isHeader: true)
                            .padding(.horizontal, 14)
                            .frame(height: ProcessTableLayoutContract.headerHeight)
                            .background(InstrumentInk.meter.opacity(0.065))
                            .id(Self.topAnchorID)
                        Divider()

                        if isLoading || committed == nil, cachedVisibleRows.isEmpty {
                            loadingRows(widths: displayedColumnWidths)
                        } else if cachedVisibleRows.isEmpty {
                            ContentUnavailableView(
                                emptyStateTitle ?? L10n.text("正在建立应用基线"),
                                systemImage: emptyStateSymbol
                            )
                                .frame(width: displayedColumnWidths.tableWidth)
                                .frame(minHeight: 180)
                        } else {
                            LazyVStack(spacing: 0) {
                                ForEach(cachedVisibleRows) { row in
                                    activeRow(row, widths: displayedColumnWidths).id(row.id)
                                    Divider().opacity(0.48).padding(.leading, 54).padding(.trailing, 14)
                                }
                            }
                        }
                    }
                    .frame(width: displayedColumnWidths.tableWidth, alignment: .leading)
                    .background {
                        ProcessTableScrollObserver(
                            onStart: hoverCoordinator.scrollingStarted,
                            onEnd: finishScrolling,
                            viewportWidth: availableTableWidth
                        )
                    }
                }
                .frame(
                    maxWidth: .infinity,
                    maxHeight: pageSize == nil ? nil : .infinity,
                    alignment: .leading
                )
                .scrollIndicators(displayedColumnWidths.tableWidth > availableTableWidth ? .automatic : .hidden,
                                  axes: .horizontal)
                .defaultScrollAnchor(.topLeading)

                if pageSize != nil {
                    if !cachedVisibleRows.isEmpty { pagination(proxy: proxy, availableTableWidth: availableTableWidth) }
                    else if isLoading || committed == nil {
                        DashboardShape(width: 108, height: 14).frame(maxWidth: .infinity).frame(height: 42)
                            .background(.bar).overlay(alignment: .top) { Divider() }
                    }
                }
            }
            .onHover { isHovered in
                hoverCoordinator.tableHoverChanged(
                    isHovered,
                    processes: processes,
                    systemLayerActivity: systemLayerActivity
                )
                if !isHovered && keyboardID == nil {
                    refreshCachedRows()
                }
            }
            .focusable().focusEffectDisabled().focused($tableFocused)
            .overlay(alignment: .bottom) {
                if tableFocused && keyboardID == nil {
                    Capsule().fill(Color.accentColor).frame(width: 24, height: 2).padding(.bottom, 3)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onChange(of: focusTableRequest) { _, _ in
                tableFocused = true
                if submitted == committed { _ = moveSelection(by: 1, proxy: proxy) }
            }
            .onKeyPress(.downArrow) { moveSelection(by: 1, proxy: proxy) }
            .onKeyPress(.upArrow) { moveSelection(by: -1, proxy: proxy) }
            .onKeyPress(.return) {
                guard let row = cachedVisibleRows.first(where: { $0.id == keyboardID }),
                      case let .process(item) = row else { return .ignored }
                select(item.process)
                return .handled
            }
            .onKeyPress(.escape) { keyboardID = nil; refreshCachedRows(); return .handled }
            .onChange(of: tableFocused) { _, focused in
                if !focused { keyboardID = nil; refreshCachedRows() }
            }
            .overlay(alignment: .bottomTrailing) {
                if showQueryProgress && submitted != committed {
                    ProgressView().controlSize(.small).padding(10)
                } else if submitted == committed && committed?.revision.sample != contentRevision.sample,
                          hoverCoordinator.frozenProcesses != nil || keyboardID != nil {
                    Label(L10n.text("有更新"), systemImage: "arrow.clockwise")
                        .font(.caption).foregroundStyle(InstrumentDesign.ColorRole.diskRead).padding(14)
                } else if pageSize != nil && !cachedVisibleRows.isEmpty {
                    Text(L10n.format("%d 项", sortedRows.count))
                        .font(.caption.monospacedDigit()).foregroundStyle(InstrumentInk.secondary).padding(14)
                }
            }
            .task(id: submitted != committed && pageActive) {
                showQueryProgress = false
                guard pageActive, submitted != committed else { return }
                try? await Task.sleep(for: .milliseconds(160))
                if !Task.isCancelled { showQueryProgress = true }
            }
            .onChange(of: pageActive, initial: true) { _, active in
                if active { refreshCachedRows() } else { cancelQuery() }
            }
            .onChange(of: contentRevision) { oldRevision, newRevision in
                let queryChanged = oldRevision.query != newRevision.query
                if queryChanged { keyboardID = nil; hoverCoordinator.reset() }
                guard queryChanged || (keyboardID == nil && hoverCoordinator.frozenProcesses == nil) else { return }
                guard Self.shouldRefreshContent(
                    oldRevision: oldRevision,
                    newRevision: newRevision,
                    isScrolling: hoverCoordinator.isScrolling
                ) else { return }
                refreshCachedRows(requestedPage: queryChanged ? 0 : nil)
                if queryChanged { scrollToTop(proxy) }
            }
            .onChange(of: sortRevision) { _, _ in
                keyboardID = nil
                refreshCachedRows(requestedPage: 0)
                scrollToTop(proxy)
            }
            .onDisappear {
                cancelQuery()
                hoverCoordinator.reset()
            }
        }
    }

    private var sortRevision: ProcessTableSortRevision {
        ProcessTableSortRevision(key: sortKey, ascending: ascending)
    }

    static func shouldRefreshContent(
        oldRevision: ProcessTableRevision,
        newRevision: ProcessTableRevision,
        isScrolling: Bool
    ) -> Bool {
        oldRevision.query != newRevision.query || !isScrolling
    }

    private func pagination(proxy: ScrollViewProxy, availableTableWidth: CGFloat) -> some View {
        HStack(spacing: 10) {
            Spacer()
            Button {
                showPage(pageIndex - 1, proxy: proxy)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold)).frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(PageStepStyle())
            .disabled(pageIndex == 0)
            .help(L10n.text("上一页"))
            .accessibilityLabel(L10n.text("上一页"))

            Text(L10n.format("第 %d / %d 页", pageIndex + 1, totalPages))
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(InstrumentInk.strong)
                .frame(minWidth: 72)
                .contentTransition(reduced ? .identity : .numericText())
                .animation(reduced ? nil : InstrumentDesign.Motion.disclosure, value: pageIndex)

            Button {
                showPage(pageIndex + 1, proxy: proxy)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold)).frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(PageStepStyle())
            .disabled(pageIndex + 1 >= totalPages)
            .help(L10n.text("下一页"))
            .accessibilityLabel(L10n.text("下一页"))
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(InstrumentDesign.ColorRole.diskRead.opacity(0.028))
        .overlay(alignment: .leading) {
            HStack(spacing: 12) {
                InstrumentGlyph.drive.label(L10n.text("全盘 I/O 合计"))
                if availableTableWidth > 880 {
                    Divider().frame(height: 13)
                    EvidenceLabel(text: "I/O · CPU · 网络 · 当前用户可见", symbol: "person.crop.circle.badge.checkmark")
                }
            }
            .font(.caption).foregroundStyle(InstrumentInk.secondary).padding(.leading, 16)
            .help(L10n.text("I/O · CPU · 网络 · 当前用户可见"))
        }
        .overlay(alignment: .top) { Divider().opacity(0.65) }
    }

    private func showPage(_ requestedPage: Int, proxy: ScrollViewProxy) {
        keyboardID = nil
        projectPage(requestedPage)
        scrollToTop(proxy)
    }

    private func scrollToTop(_ proxy: ScrollViewProxy) {
        Task { @MainActor in
            proxy.scrollTo(Self.topAnchorID, anchor: .topLeading)
        }
    }

    private func finishScrolling() {
        hoverCoordinator.scrollingEnded()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, !hoverCoordinator.isScrolling, keyboardID == nil else { return }
            refreshCachedRows()
        }
    }

    @ViewBuilder
    private func activeRow(
        _ row: ProcessTableRowPresentation,
        widths: ProcessColumnWidths
    ) -> some View {
        switch row {
        case let .process(presentation):
            let process = presentation.process
            Button {
                select(process)
            } label: {
                processColumns(presentation, widths: widths)
                    .padding(.horizontal, 14)
                    .frame(height: ProcessTableLayoutContract.rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ProcessRowButtonStyle(
                isSelected: selectedProcessID == process.id || keyboardID == process.id,
                isHovered: hoverCoordinator.activeProcessID == process.id
            ))
            .frame(height: ProcessTableLayoutContract.rowHeight)
            .accessibilityLabel(presentation.displayName)
            .accessibilityValue(presentation.accessibilityValue)
            .accessibilityHint(L10n.text("按下打开详情"))
            .onContinuousHover { phase in
                updateContinuousHover(for: process, phase: phase)
            }
            .popover(
                isPresented: popoverBinding(for: process.id),
                attachmentAnchor: .rect(.bounds)
            ) {
                ProcessHoverCard(process: hoverCoordinator.presentation?.process ?? process)
            }
        case let .systemLayer(presentation):
            Button {
                isSystemLayerExplanationPresented.toggle()
            } label: {
                systemLayerColumns(presentation, widths: widths)
                    .padding(.horizontal, 14)
                    .frame(height: ProcessTableLayoutContract.rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(height: ProcessTableLayoutContract.rowHeight)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.42))
            .popover(isPresented: $isSystemLayerExplanationPresented) {
                SystemLayerExplanationView()
            }
            .accessibilityLabel(presentation.displayName)
            .accessibilityValue(presentation.accessibilityValue)
            .accessibilityHint(L10n.text("按下查看统计口径"))
        }
    }

    private func processColumns(
        widths: ProcessColumnWidths,
        isHeader: Bool = false
    ) -> some View {
        HStack(spacing: 0) {
            sortButton("应用", key: .name, width: widths[.application])
            resizeHandle(after: .application, widths: widths)
            sortButton("CPU · 5 秒", key: .cpuCurrent, width: widths[.cpu])
            resizeHandle(after: .cpu, widths: widths)
            sortButton("写入总量", key: .writeTotal, width: widths[.writeTotal])
            resizeHandle(after: .writeTotal, widths: widths)
            sortButton("当前写入", key: .writeCurrent, width: widths[.writeCurrent])
            resizeHandle(after: .writeCurrent, widths: widths)
            sortButton("写入峰值", key: .writePeak, width: widths[.writePeak])
            resizeHandle(after: .writePeak, widths: widths)
            sortButton("下载平均", key: .networkDownload, width: widths[.networkDownload])
            resizeHandle(after: .networkDownload, widths: widths)
            sortButton("上传平均", key: .networkUpload, width: widths[.networkUpload])
            resizeHandle(after: .networkUpload, widths: widths)
        }
        .font(.system(size: 12, weight: isHeader ? .semibold : .regular))
        .foregroundStyle(.secondary)
    }

    private func processColumns(
        _ presentation: ProcessRowPresentation,
        widths: ProcessColumnWidths
    ) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 9) {
                ProcessIcon(process: presentation.process, size: 29).equatable()
                VStack(alignment: .leading, spacing: 3) {
                    Text(presentation.displayName).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                    if presentation.process.memberCount > 1 {
                        Text(L10n.format("%d 个进程", presentation.process.memberCount))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .frame(width: widths[.application], alignment: .leading)
            .help(presentation.process.executablePath)

            columnGap()
            processMetric(presentation.cpu, key: .cpuCurrent, row: presentation, width: widths[.cpu])
            columnGap()
            processMetric(presentation.totalWrite, key: .writeTotal, row: presentation, width: widths[.writeTotal])
            columnGap()
            processMetric(presentation.currentWrite, key: .writeCurrent, row: presentation, width: widths[.writeCurrent])
            columnGap()
            processMetric(presentation.peakWrite, key: .writePeak, row: presentation, width: widths[.writePeak])
            columnGap()
            processMetric(presentation.networkDownload, key: .networkDownload, row: presentation, width: widths[.networkDownload])
            columnGap()
            processMetric(presentation.networkUpload, key: .networkUpload, row: presentation, width: widths[.networkUpload])
            columnGap()
        }
        .font(.callout)
    }

    private func systemLayerColumns(
        _ presentation: SystemLayerRowPresentation,
        widths: ProcessColumnWidths
    ) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 9) {
                InstrumentGlyph.drive.icon(19)
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(presentation.displayName)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(presentation.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: widths[.application], alignment: .leading)

            columnGap()
            optionalMetric(presentation.cpu, width: widths[.cpu])
            columnGap()
            optionalMetric(presentation.totalWrite, width: widths[.writeTotal])
            columnGap()
            optionalMetric(presentation.currentWrite, width: widths[.writeCurrent])
            columnGap()
            optionalMetric(presentation.peakWrite, width: widths[.writePeak])
            columnGap()
            optionalMetric(presentation.networkDownload, width: widths[.networkDownload])
            columnGap()
            optionalMetric(presentation.networkUpload, width: widths[.networkUpload])
            columnGap()
        }
        .font(.callout)
    }

    private func optionalMetric(_ value: String?, width: CGFloat) -> some View {
        metricText(value ?? L10n.text("缺口"), width: width)
            .foregroundStyle(value == nil ? .secondary : .primary)
    }

    private func loadingRows(widths: ProcessColumnWidths) -> some View {
        let count = ProcessTableLayoutContract.loadingRowCount(pageSize: pageSize ?? Self.appsPageSize,
                                                              knownCount: loadingCount > 0 ? loadingCount : processes.count)
        return LazyVStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { _ in
                loadingProcessColumns(widths: widths)
                    .padding(.horizontal, 14)
                    .frame(height: ProcessTableLayoutContract.rowHeight)
                Divider().opacity(0.48).padding(.leading, 54).padding(.trailing, 14)
            }
        }
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func loadingProcessColumns(widths: ProcessColumnWidths) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.quaternary)
                    .frame(width: 29, height: 29)
                VStack(alignment: .leading, spacing: 3) {
                    RoundedRectangle(cornerRadius: 3).fill(.quaternary).frame(width: 82, height: 12)
                    Text(L10n.text("全盘 I/O 合计"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: widths[.application], alignment: .leading)

            columnGap()
            metricText("00.0%", width: widths[.cpu])
            columnGap()
            metricText("000 MB", width: widths[.writeTotal])
            columnGap()
            metricText("0.00 MB/s", width: widths[.writeCurrent])
            columnGap()
            metricText("0.00 MB/s", width: widths[.writePeak])
            columnGap()
            metricText("0.00 MB/s", width: widths[.networkDownload])
            columnGap()
            metricText("0.00 MB/s", width: widths[.networkUpload])
            columnGap()
        }
        .font(.callout)
    }

    /// Compare only the committed metric, using a single scale for this page.
    /// A new sort can be pending while the old page is still interactive.
    private func processMetric(_ text: String, key: ProcessSortKey, row: ProcessRowPresentation, width: CGFloat) -> some View {
        let active = committed?.sort.key == key
        return metricText(text, width: width)
            .fontWeight(active ? .semibold : .regular)
            .overlay(alignment: .bottomTrailing) {
                if active, let value = ActiveAppRow.process(row.process).metric(for: key),
                   let fraction = Self.relativeLevel(value, peak: pagePeak) {
                    let span = min(width - 8, 94)
                    Capsule().fill(InstrumentInk.track)
                        .frame(width: span, height: 3)
                        .overlay(alignment: .leading) {
                            Capsule().fill(InstrumentInk.meter).frame(width: span * fraction)
                        }
                        .offset(y: 7).accessibilityHidden(true).allowsHitTesting(false)
                }
            }
    }

    nonisolated static func relativeLevel(_ value: Double, peak: Double) -> CGFloat? {
        guard value.isFinite, value > 0, peak.isFinite, peak > 0 else { return nil }
        return min(1, value / peak)
    }

    private func metricText(_ text: String, width: CGFloat) -> some View {
        let missing = text == missingMetricLabel
        return Text(verbatim: missing ? "—" : text)
            .foregroundStyle(missing ? .tertiary : .primary)
            .accessibilityLabel(text)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(width: width, alignment: .trailing)
    }

    private func columnGap() -> some View {
        Color.clear.frame(width: ProcessColumn.resizeHandleWidth)
    }

    private func resizeHandle(
        after column: ProcessColumn,
        widths: ProcessColumnWidths
    ) -> some View {
        ProcessColumnResizeHandle(
            width: widths[column],
            limits: column.limits,
            onChange: { columnWidths[column] = $0 },
            onEnd: { columnWidths.save() }
        )
    }

    private func sortButton(
        _ title: String,
        key: ProcessSortKey,
        width: CGFloat
    ) -> some View {
        Button {
            if sortKey == key {
                ascending.toggle()
            } else {
                sortKey = key
                ascending = key == .name
            }
        } label: {
            HStack(spacing: 3) {
                if key != .name {
                    Spacer(minLength: 0)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        key.glyph.icon(14, weight: 1.9)
                        Text(L10n.text(title))
                    }.fixedSize()
                    Text(L10n.text(title)).lineLimit(1).minimumScaleFactor(0.72)
                }
                if sortKey == key {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(ascending ? 180 : 0))
                        .animation(reduced ? nil : InstrumentDesign.Motion.selection, value: ascending)
                }
                if key == .name {
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 5)
            .frame(width: width, height: 34, alignment: key == .name ? .leading : .trailing)
            .foregroundStyle(sortKey == key ? InstrumentDesign.ColorRole.diskRead : Color.secondary)
            .background {
                if sortKey == key {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(InstrumentDesign.ColorRole.diskRead.opacity(0.10))
                        .padding(.vertical, 3)
                }
            }
            .contentShape(Rectangle())
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: sortKey)
        }
        .buttonStyle(SidebarItemStyle(indicator: false))
        .help(L10n.format("按%@排序", L10n.text(title)))
        .accessibilityLabel(L10n.format("按%@排序", L10n.text(title)))
    }

    private func cancelQuery() {
        queryTask?.cancel()
        queryTask = nil
        submitted = committed
    }

    private func refreshCachedRows(requestedPage: Int? = nil) {
        guard pageActive, !isLoading else { return }
        let key = ProcessQueryKey(revision: contentRevision, sort: sortRevision, active: pageActive)
        guard key != submitted else { return }
        let debounce = submitted?.revision.query != contentRevision.query && !contentRevision.query.isEmpty
        cancelQuery()
        submitted = key
        let input = processes, system = systemLayerActivity
        queryTask = Task { @MainActor in
            if debounce { try? await Task.sleep(for: .milliseconds(90)) }
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) { [limit] in
                let matches = ProcessesView.filter(input, query: key.revision.query)
                guard !Task.isCancelled else { return [ActiveAppRow]() }
                return Self.visibleRows(Self.rows(from: matches, systemLayerActivity: system),
                                        limit: limit, sortKey: key.sort.key, ascending: key.sort.ascending)
            }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, submitted == key else { return }
            sortedRows = result
            committed = key
            projectPage(requestedPage ?? pageIndex)
        }
    }

    private func projectPage(_ requestedPage: Int) {
        let projection = Self.page(sortedRows, pageSize: pageSize, requestedPage: requestedPage)
        let metric = committed?.sort.key ?? sortKey
        pagePeak = projection.rows.reduce(0.0) { peak, row in
            guard let value = row.metric(for: metric), value.isFinite else { return peak }
            return max(peak, value)
        }
        cachedVisibleRows = projection.rows.map(Self.presentation)
        pageIndex = projection.pageIndex
        totalPages = projection.totalPages
    }

    private func moveSelection(by delta: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        guard !sortedRows.isEmpty, submitted == committed else { return .ignored }
        let size = pageSize ?? sortedRows.count
        let local = cachedVisibleRows.firstIndex { $0.id == keyboardID }
        let index = min(sortedRows.count - 1, max(0, pageIndex * size + (local.map { $0 + delta } ?? 0)))
        let id = sortedRows[index].id
        if pageIndex != index / size { projectPage(index / size) }
        keyboardID = id
        Task { @MainActor in proxy.scrollTo(id) }
        return .handled
    }

    nonisolated static func rows(
        from processes: [ProcessActivity],
        systemLayerActivity: SystemLayerActivity?
    ) -> [ActiveAppRow] {
        var rows = processes.map(ActiveAppRow.process)
        if let systemLayerActivity { rows.append(.systemLayer(systemLayerActivity)) }
        return rows
    }

    static func presentation(for row: ActiveAppRow) -> ProcessTableRowPresentation {
        switch row {
        case let .process(process):
            let missing = L10n.text("缺口")
            let cpu = process.currentUnavailableMetrics.contains(.cpu) ? missing : PercentFormatter.cpu(process.currentCPUPercent)
            let currentRead = process.currentUnavailableMetrics.contains(.read) ? missing : ByteRateFormatter.rate(process.currentReadBytesPerSecond)
            let currentWrite = process.currentUnavailableMetrics.contains(.write) ? missing : ByteRateFormatter.rate(process.currentWriteBytesPerSecond)
            return .process(ProcessRowPresentation(
                process: process,
                displayName: process.localizedDisplayName,
                subtitle: process.memberCount > 1
                    ? L10n.format("%d 个进程 · 全盘合计", process.memberCount)
                    : L10n.text("全盘 I/O 合计"),
                cpu: cpu,
                totalWrite: row.writtenBytes.map(ByteRateFormatter.bytes) ?? missing,
                currentWrite: currentWrite,
                peakWrite: ByteRateFormatter.rate(process.peakWriteBytesPerSecond),
                networkDownload: process.isNetworkAvailable
                    ? ByteRateFormatter.rate(process.averageNetworkReceiveBytesPerSecond)
                    : missing,
                networkUpload: process.isNetworkAvailable
                    ? ByteRateFormatter.rate(process.averageNetworkSendBytesPerSecond)
                    : missing,
                accessibilityValue: [
                    ProcessLoadAssessment.assess(process).title,
                    "\(L10n.text("CPU · 5 秒")): \(cpu)",
                    "\(L10n.text("读取")): \(currentRead)",
                    "\(L10n.text("写入")): \(currentWrite)"
                ].joined(separator: ". ")
            ))
        case let .systemLayer(activity):
            let missing = L10n.text("缺口")
            let cpu = activity.currentCPUPercent.map(PercentFormatter.cpu)
            let totalWrite = activity.totalWriteBytes.map(ByteRateFormatter.bytes)
            let currentWrite = activity.currentWriteBytesPerSecond.map(ByteRateFormatter.rate)
            let peakWrite = activity.peakWriteBytesPerSecond.map(ByteRateFormatter.rate)
            let networkDownload = activity.averageNetworkReceiveBytesPerSecond.map(ByteRateFormatter.rate)
            let networkUpload = activity.averageNetworkSendBytesPerSecond.map(ByteRateFormatter.rate)
            return .systemLayer(SystemLayerRowPresentation(
                activity: activity,
                displayName: L10n.text("macOS 与存储层"),
                subtitle: L10n.text("系统服务、文件系统及无法进一步拆分的活动"),
                cpu: cpu,
                totalWrite: totalWrite,
                currentWrite: currentWrite,
                peakWrite: peakWrite,
                networkDownload: networkDownload,
                networkUpload: networkUpload,
                accessibilityValue: [
                    "\(L10n.text("CPU · 5 秒")): \(cpu ?? missing)",
                    "\(L10n.text("写入总量")): \(totalWrite ?? missing)",
                    "\(L10n.text("当前写入")): \(currentWrite ?? missing)",
                    "\(L10n.text("写入峰值")): \(peakWrite ?? missing)",
                    "\(L10n.text("下载平均")): \(networkDownload ?? missing)",
                    "\(L10n.text("上传平均")): \(networkUpload ?? missing)"
                ].joined(separator: ". ")
            ))
        }
    }

    nonisolated static func visibleRows(
        _ rows: [ActiveAppRow],
        limit: Int?,
        sortKey: ProcessSortKey,
        ascending: Bool
    ) -> [ActiveAppRow] {
        if limit == 0 { return [] }
        // Sort small keys, not ProcessActivity values carrying full sample histories.
        // Localize the system row once even if a fixture supplies several aggregates.
        let systemName = L10n.text("macOS 与存储层")
        let keys = rows.map { row -> (name: String, metric: Double?, id: String) in
            let name: String
            switch row {
            case .process(let process): name = process.localizedDisplayName
            case .systemLayer: name = systemName
            }
            return (name, row.metric(for: sortKey), row.id)
        }
        func precedes(_ left: Int, _ right: Int) -> Bool {
            let lhs = keys[left], rhs = keys[right]
            if sortKey != .name {
                switch (lhs.metric, rhs.metric) {
                case let (a?, b?) where a != b: return ascending ? a < b : a > b
                case (_?, nil): return true
                case (nil, _?): return false
                default: break
                }
            }
            if lhs.name != rhs.name {
                let comparison = lhs.name.localizedStandardCompare(rhs.name)
                if comparison != .orderedSame {
                    return sortKey == .name && !ascending ? comparison == .orderedDescending : comparison == .orderedAscending
                }
            }
            return lhs.id < rhs.id
        }

        guard let limit, limit > 0, rows.count > limit else {
            return keys.indices.sorted(by: precedes).map { rows[$0] }
        }
        var indices: [Int]
        if limit <= OverviewLayoutContract.applicationRowLimit {
            // A full sort spends most of its time comparing names of idle apps
            // that cannot enter the overview. Keep a stable, bounded prefix.
            indices = []
            indices.reserveCapacity(limit)
            for index in keys.indices {
                if indices.count == limit, let last = indices.last, !precedes(index, last) { continue }
                var low = 0, high = indices.count
                while low < high {
                    let middle = (low + high) / 2
                    if precedes(index, indices[middle]) { high = middle } else { low = middle + 1 }
                }
                if indices.count == limit { indices.removeLast() }
                indices.insert(index, at: low)
            }
        } else {
            indices = Array(keys.indices.sorted(by: precedes).prefix(limit))
        }
        if !indices.contains(where: { rows[$0].isSystemLayer }), let system = rows.firstIndex(where: \.isSystemLayer) {
            indices[limit - 1] = system
        }
        return indices.map { rows[$0] }
    }

    nonisolated static func page(
        _ rows: [ActiveAppRow],
        pageSize: Int?,
        requestedPage: Int
    ) -> ProcessTablePage {
        guard let pageSize, pageSize > 0 else {
            return ProcessTablePage(rows: rows, pageIndex: 0, totalPages: 1)
        }
        let totalPages = max(1, (rows.count + pageSize - 1) / pageSize)
        let pageIndex = min(max(0, requestedPage), totalPages - 1)
        let startIndex = pageIndex * pageSize
        let endIndex = min(startIndex + pageSize, rows.count)
        let visibleRows = startIndex < endIndex ? Array(rows[startIndex..<endIndex]) : []
        return ProcessTablePage(
            rows: visibleRows,
            pageIndex: pageIndex,
            totalPages: totalPages
        )
    }

    private func select(_ process: ProcessActivity) {
        hoverCoordinator.clearForSelection()
        onSelect(process)
    }

    private func updateContinuousHover(
        for process: ProcessActivity,
        phase: HoverPhase
    ) {
        switch phase {
        case .active:
            hoverCoordinator.enterOrMove(
                process: process,
                processes: processes
            )
        case .ended:
            hoverCoordinator.endHover(for: process.id)
        }
    }

    private func popoverBinding(for processID: ProcessActivity.ID) -> Binding<Bool> {
        Binding(
            get: {
                hoverCoordinator.activeProcessID == processID
                    && hoverCoordinator.presentation?.process.id == processID
            },
            set: { isPresented in
                if !isPresented {
                    hoverCoordinator.popoverDismissed(for: processID)
                }
            }
        )
    }

}

struct ProcessTableViewportWidthCoalescer {
    static let liveResizeThreshold: CGFloat = 8

    private(set) var lastReportedWidth: CGFloat?

    mutating func reportableWidth(
        _ width: CGFloat,
        isWindowLiveResizing: Bool,
        force: Bool = false
    ) -> CGFloat? {
        guard width.isFinite, width > 0 else { return nil }
        let threshold = isWindowLiveResizing ? Self.liveResizeThreshold : 0.5
        if !force,
           let lastReportedWidth,
           abs(width - lastReportedWidth) < threshold {
            return nil
        }
        lastReportedWidth = width
        return width
    }
}

private struct ProcessTableScrollObserver: NSViewRepresentable {
    let onStart: @MainActor () -> Void
    let onEnd: @MainActor () -> Void
    let viewportWidth: CGFloat

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) {
        view.onStart = onStart
        view.onEnd = onEnd
        view.attach()
        view.updateViewportWidth(viewportWidth)
    }

    final class Observer: NSView {
        var onStart: (() -> Void)?
        var onEnd: (() -> Void)?
        private var lastWidth: CGFloat?
        private weak var observed: NSScrollView?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
        }
        func attach() {
            let scroll = window == nil ? nil : enclosingScrollView
            guard observed !== scroll else { return }
            let center = NotificationCenter.default
            center.removeObserver(self)
            observed = scroll
            if let scroll {
                center.addObserver(self, selector: #selector(started), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                center.addObserver(self, selector: #selector(ended), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            }
        }
        func updateViewportWidth(_ width: CGFloat) {
            guard width > 0, width != lastWidth else { return }
            defer { lastWidth = width }
            // Width can also change through the sidebar, window tiling or a
            // cached page's reattachment, without a live-resize notification.
            guard lastWidth != nil, let scroll = observed else { return }
            let clip = scroll.contentView
            guard clip.bounds.minX > 0 else { return }
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY))
            scroll.reflectScrolledClipView(clip)
        }
        @objc private func started() { onStart?() }
        @objc private func ended() { onEnd?() }
    }
}

enum ActiveAppRow: Identifiable, Sendable {
    case process(ProcessActivity)
    case systemLayer(SystemLayerActivity)

    var id: String {
        switch self {
        case let .process(process): process.id
        case let .systemLayer(activity): activity.id
        }
    }

    var displayName: String {
        switch self {
        case let .process(process): process.localizedDisplayName
        case .systemLayer: L10n.text("macOS 与存储层")
        }
    }

    var writtenBytes: UInt64? {
        switch self {
        case .process(let app): app.intervalUnavailableMetrics.contains(.write) ? nil : app.totalWriteBytes
        case .systemLayer(let layer): layer.totalWriteBytes
        }
    }

    func metric(for key: ProcessSortKey) -> Double? {
        switch (self, key) {
        case (_, .name), (.systemLayer, .readCurrent): nil
        case let (.process(value), .readCurrent): value.currentUnavailableMetrics.contains(.read) ? nil : value.currentReadBytesPerSecond
        case let (.process(value), .cpuCurrent): value.currentUnavailableMetrics.contains(.cpu) ? nil : value.currentCPUPercent
        case (_, .writeTotal): writtenBytes.map { Double($0) }
        case let (.process(value), .writeCurrent): value.currentUnavailableMetrics.contains(.write) ? nil : value.currentWriteBytesPerSecond
        case let (.process(value), .writePeak): value.peakWriteBytesPerSecond
        case let (.process(value), .networkDownload): value.isNetworkAvailable ? value.averageNetworkReceiveBytesPerSecond : nil
        case let (.process(value), .networkUpload): value.isNetworkAvailable ? value.averageNetworkSendBytesPerSecond : nil
        case let (.systemLayer(value), .cpuCurrent): value.currentCPUPercent
        case let (.systemLayer(value), .writeCurrent): value.currentWriteBytesPerSecond
        case let (.systemLayer(value), .writePeak): value.peakWriteBytesPerSecond
        case let (.systemLayer(value), .networkDownload): value.averageNetworkReceiveBytesPerSecond
        case let (.systemLayer(value), .networkUpload): value.averageNetworkSendBytesPerSecond
        }
    }

    var isSystemLayer: Bool {
        id == SystemLayerActivity.stableID
    }
}

private struct SystemLayerExplanationView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            InstrumentGlyph.drive.label(L10n.text("macOS 与存储层"))
                .font(.headline)
            Text(L10n.text("汇总整机与可见应用之间的采样差值，包括受保护的系统服务、文件系统写回及存储层活动。"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(L10n.text("只有可比较的采样才显示数值；缺口不会被当作 0。"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }
}

private struct PageStepStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.instrumentReduceMotion) private var reduced
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(InstrumentInk.accent.opacity(enabled ? 1 : 0.35))
            .background(InstrumentInk.accent.opacity(enabled && hovered ? 0.12 : 0),
                        in: RoundedRectangle(cornerRadius: 7))
            .scaleEffect(configuration.isPressed && !reduced ? 0.86 : 1)
            .onHover { hovered = $0 }
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: hovered)
            .animation(reduced ? nil : InstrumentDesign.Motion.disclosure, value: configuration.isPressed)
    }
}

private struct ProcessRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    let isHovered: Bool

    @Environment(\.instrumentReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(InstrumentInk.accent.opacity(configuration.isPressed ? 0.19 : isSelected ? 0.12 : isHovered ? 0.055 : 0))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .overlay(alignment: .leading) {
                        Capsule().fill(InstrumentInk.accent).frame(width: 3, height: isSelected ? 22 : 0).padding(.leading, 6)
                    }
                    .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: isHovered)
                    .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: configuration.isPressed)
                    .animation(reduced ? nil : InstrumentDesign.Motion.selection, value: isSelected)
            }
    }
}

enum ProcessColumn: String, CaseIterable {
    case application
    case cpu
    case writeTotal
    case writeCurrent
    case writePeak
    case networkDownload
    case networkUpload

    static let resizeHandleWidth: CGFloat = 12
    static let adaptiveApplicationUpperBound: CGFloat = 360

    var defaultWidth: CGFloat {
        switch self {
        case .application: 220
        case .cpu: 92
        case .writeTotal, .writeCurrent, .writePeak: 94
        case .networkDownload, .networkUpload: 96
        }
    }

    var limits: ClosedRange<CGFloat> {
        switch self {
        case .application: 150...420
        case .cpu: 78...150
        default: 82...180
        }
    }

    var defaultsKey: String { "processTableColumnWidth.\(rawValue)" }

    var adaptiveWeight: CGFloat {
        switch self {
        case .application: 0
        case .cpu: 0.85
        case .writeTotal: 1
        case .writeCurrent, .writePeak: 1.05
        case .networkDownload, .networkUpload: 1.1
        }
    }
}

struct ProcessColumnWidths: Equatable {
    private var values: [ProcessColumn: CGFloat]

    static let horizontalPadding: CGFloat = 28

    static var defaults: ProcessColumnWidths {
        ProcessColumnWidths(values: Dictionary(uniqueKeysWithValues: ProcessColumn.allCases.map {
            ($0, $0.defaultWidth)
        }))
    }

    subscript(column: ProcessColumn) -> CGFloat {
        get { values[column] ?? column.defaultWidth }
        set { values[column] = min(max(newValue, column.limits.lowerBound), column.limits.upperBound) }
    }

    static func load(defaults: UserDefaults = .standard) -> ProcessColumnWidths {
        var widths = ProcessColumnWidths.defaults
        for column in ProcessColumn.allCases {
            guard let stored = defaults.object(forKey: column.defaultsKey) as? Double else { continue }
            widths[column] = CGFloat(stored)
        }
        return widths
    }

    func save(defaults: UserDefaults = .standard) {
        for column in ProcessColumn.allCases {
            defaults.set(Double(self[column]), forKey: column.defaultsKey)
        }
    }

    var tableWidth: CGFloat {
        ProcessColumn.allCases.reduce(Self.horizontalPadding) { $0 + self[$1] }
            + CGFloat(ProcessColumn.allCases.count) * ProcessColumn.resizeHandleWidth
    }

    func adapted(to availableWidth: CGFloat) -> ProcessColumnWidths {
        guard availableWidth.isFinite, availableWidth > 0 else { return self }

        if availableWidth < tableWidth {
            var resolved = self
            let minimumWidth = ProcessColumn.allCases.reduce(Self.horizontalPadding) {
                $0 + $1.limits.lowerBound
            } + CGFloat(ProcessColumn.allCases.count) * ProcessColumn.resizeHandleWidth
            if availableWidth <= minimumWidth {
                for column in ProcessColumn.allCases {
                    resolved.values[column] = column.limits.lowerBound
                }
                return resolved
            }

            let deficit = tableWidth - availableWidth
            let totalCapacity = ProcessColumn.allCases.reduce(CGFloat.zero) {
                $0 + max(0, self[$1] - $1.limits.lowerBound)
            }
            guard totalCapacity > 0 else { return self }
            for column in ProcessColumn.allCases {
                let capacity = max(0, self[column] - column.limits.lowerBound)
                resolved.values[column] = self[column] - deficit * capacity / totalCapacity
            }
            return resolved
        }

        guard availableWidth > tableWidth else { return self }

        var resolved = self
        var remaining = availableWidth - tableWidth
        let applicationWidth = self[.application]
        let applicationTarget = min(
            max(applicationWidth, availableWidth * 0.22),
            max(applicationWidth, ProcessColumn.adaptiveApplicationUpperBound)
        )
        let applicationGrowth = min(remaining, max(0, applicationTarget - applicationWidth))
        resolved.values[.application] = applicationWidth + applicationGrowth
        remaining -= applicationGrowth

        let metricColumns = ProcessColumn.allCases.filter { $0 != .application }
        let totalWeight = metricColumns.reduce(CGFloat.zero) { $0 + $1.adaptiveWeight }
        for column in metricColumns {
            resolved.values[column] = self[column] + remaining * column.adaptiveWeight / totalWeight
        }
        return resolved
    }
}

private struct ProcessColumnResizeHandle: View {
    let width: CGFloat
    let limits: ClosedRange<CGFloat>
    let onChange: (CGFloat) -> Void
    let onEnd: () -> Void
    @State private var dragStartWidth: CGFloat?
    @State private var isHovered = false
    @State private var isDragging = false

    var body: some View {
        Rectangle()
            .fill(
                isHovered || isDragging
                    ? Color.accentColor.opacity(0.75)
                    : Color.secondary.opacity(0.16)
            )
            .frame(width: 1, height: 20)
            .frame(width: ProcessColumn.resizeHandleWidth, height: 34)
            .contentShape(Rectangle())
            .onHover { isInside in
                isHovered = isInside
                (isInside ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
            }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        if dragStartWidth == nil { dragStartWidth = width }
                        isDragging = true
                        let proposed = (dragStartWidth ?? width) + value.translation.width
                        onChange(min(max(proposed, limits.lowerBound), limits.upperBound))
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                        isDragging = false
                        onEnd()
                    }
            )
    }
}

enum ProcessSortKey: Equatable, Sendable {
    case readCurrent
    case name
    case cpuCurrent
    case writeTotal
    case writeCurrent
    case writePeak
    case networkDownload
    case networkUpload

    var glyph: InstrumentGlyph {
        switch self {
        case .name: .applications
        case .cpuCurrent: .chip
        case .writeCurrent: .activity
        case .writeTotal: .drive
        case .writePeak: .history
        case .readCurrent, .networkDownload: .write
        case .networkUpload: .read
        }
    }
}

struct ProcessDetailSheet: View {
    let store: MonitorStore
    let processID: ProcessActivity.ID
    let updatesLive: Bool
    @State private var process: ProcessActivity
    @State private var chartPoints: [ProcessMetricPoint]
    @State private var chartsReady = false
    @State private var isProcessAvailable = true
    @State private var selectedSection: ProcessDetailSection = .overview
    @State private var fileAccessTrace: FileAccessTraceStore
    @AccessibilityFocusState private var headerIsFocused: Bool

    init(
        store: MonitorStore,
        presentation: ProcessDetailPresentation,
        traceActivityRegistry: TraceActivityRegistry
    ) {
        self.store = store
        processID = presentation.id
        updatesLive = presentation.updatesLive
        _process = State(initialValue: presentation.process)
        _chartPoints = State(initialValue: [])
        _fileAccessTrace = State(initialValue: FileAccessTraceStore(
            activityRegistry: traceActivityRegistry
        ))
    }

    var body: some View {
        detail
            .task {
                headerIsFocused = true
                await runPresentationLifecycle()
            }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            detailHeader

            Divider()

            if selectedSection == .overview {
                overviewContent
            } else {
                ProcessFileActivityView(
                    process: process,
                    volumes: store.volumes,
                    traceStore: fileAccessTrace
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { InstrumentCanvas() }
        .onDisappear {
            fileAccessTrace.stop()
        }
    }

    private var detailHeader: some View {
        HStack(spacing: 18) {
            HStack(spacing: 13) {
                ProcessIcon(process: process, size: 54).equatable()
                VStack(alignment: .leading, spacing: 3) {
                    Text(process.localizedDisplayName)
                        .font(.system(size: 25, weight: .semibold))
                        .lineLimit(1)
                        .accessibilityFocused($headerIsFocused)
                    Text(process.memberCount == 1
                        ? L10n.format("PID %d", process.pids.first ?? 0)
                        : L10n.format("%d 个进程聚合", process.memberCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: 190, maxWidth: .infinity, alignment: .leading)

            GlassSegmentedControl("详情视图", selection: $selectedSection) {
                ForEach(ProcessDetailSection.allCases) { section in
                    Text(section.title).tag(section)
                }
            }
            .frame(width: 250)

            EvidenceLabel(
                text: isProcessAvailable ? "当前用户实测" : "应用样本已结束",
                symbol: isProcessAvailable ? "checkmark.circle" : "clock.badge.xmark",
                color: isProcessAvailable ? .green : .secondary
            )
            .frame(minWidth: 150, maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .visualEffectMaterialBackground(.ultraThinMaterial)
    }

    private var overviewContent: some View {
        ProcessDetailOverview(
            process: process,
            points: chartPoints,
            chartsReady: chartsReady,
            isProcessAvailable: isProcessAvailable,
            systemMemory: store.systemMemory
        )
    }

    private func runPresentationLifecycle() async {
        await Task.yield()
        guard !Task.isCancelled else { return }

        let initialMetrics = process.metrics
        let initialPoints = await Task.detached(priority: .userInitiated) {
            Self.optimizedChartPoints(initialMetrics)
        }.value
        guard !Task.isCancelled else { return }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            chartPoints = initialPoints
            chartsReady = true
        }

        guard updatesLive else { return }
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(max(1, store.samplingInterval)))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard let latest = store.processes.first(where: { $0.id == processID }) else {
                withTransaction(transaction) { isProcessAvailable = false }
                continue
            }
            let hasNewSample = latest.lastActivity != process.lastActivity
                || latest.metrics.last?.timestamp != process.metrics.last?.timestamp
            guard hasNewSample || !isProcessAvailable else { continue }
            let points = await Task.detached(priority: .userInitiated) {
                Self.optimizedChartPoints(latest.metrics)
            }.value
            guard !Task.isCancelled else { return }
            withTransaction(transaction) {
                process = latest
                chartPoints = points
                isProcessAvailable = true
            }
        }
    }

    nonisolated private static func optimizedChartPoints(
        _ points: [ProcessMetricPoint]
    ) -> [ProcessMetricPoint] {
        downsampledChartPoints(points, maxCount: 120, segment: { $0.networkSegment }) {
            [
                $0.readBytesPerSecond,
                $0.writeBytesPerSecond,
                $0.cpuPercent,
                $0.networkReceiveBytesPerSecond,
                $0.networkSendBytesPerSecond,
                Double($0.memoryBytes)
            ]
        }
    }
}

enum ProcessDetailSection: String, CaseIterable, Identifiable {
    case overview
    case files

    var id: String { rawValue }
    var title: String { L10n.text(self == .overview ? "概览" : "文件活动") }
}

private struct FileAccessDirectory: Identifiable, Equatable, Sendable {
    let path: String
    let displayName: String
    let volumeName: String
    let modes: Set<OpenFileAccessMode>
    let fileCount: Int
    let lastChangedAt: Date?
    let changeObservationStatus: FileChangeObservationStatus
    let isCurrentlyOpen: Bool

    var id: String { path }
}

private struct TrackedFileLocation: Sendable {
    let row: FileAccessDirectory
    let firstObservedAt: Date
    let lastSeenOpenAt: Date
}

private struct FileActivityRefreshProjection: Sendable {
    let rows: [FileAccessDirectory]
    let trackedLocations: [String: TrackedFileLocation]
    let changesUnavailable: Bool
    let summary: FileActivityRowSummary
}

private struct FileActivityRowSummary: Sendable {
    static let empty = Self(
        writableCount: 0,
        changedCount: 0,
        openFileCount: 0,
        fileCountHistogram: []
    )

    let writableCount: Int
    let changedCount: Int
    let openFileCount: Int
    let fileCountHistogram: [Double]
}

private enum FileActivityFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case writable
    case changed

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: L10n.text("全部")
        case .writable: L10n.text("可写")
        case .changed: L10n.text("最近 5 分钟修改")
        }
    }
}

private enum FileActivitySort: String, CaseIterable, Identifiable, Sendable {
    case name
    case fileCount
    case recentChange

    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: L10n.text("名称")
        case .fileCount: L10n.text("打开文件")
        case .recentChange: L10n.text("最近修改时间")
        }
    }
}

private struct ProcessFileActivityView: View {
    let process: ProcessActivity
    let volumes: [VolumeInfo]
    let traceStore: FileAccessTraceStore
    @State private var snapshot: OpenFileSnapshot?
    @State private var rows: [FileAccessDirectory] = []
    @State private var fileChangesHaveGap = false
    @State private var fileChangesObservedSince: Date?
    @State private var fileChangesUnavailable = false
    @State private var selectedPath: String?
    @State private var filter: FileActivityFilter = .all
    @State private var sort: FileActivitySort = .fileCount
    @State private var searchText = ""
    @State private var visibleRows: [FileAccessDirectory] = []
    @State private var isUpdatingVisibleRows = false
    @State private var visibleRowsTask: Task<Void, Never>?
    @State private var rowSummary = FileActivityRowSummary.empty
    @State private var trackedLocations: [String: TrackedFileLocation] = [:]
    @State private var monitoredSessions: [ProcessSession]
    @State private var monitoredVolumes: [VolumeInfo]
    @State private var isFileActivityHelpPresented = false
    @State private var tracedPath: String?
    @State private var pendingTracePath: String?
    @State private var tracePreparationError: String?
    @State private var tracePreparationTask: Task<Void, Never>?
    @State private var isObservationPaused = false

    init(
        process: ProcessActivity,
        volumes: [VolumeInfo],
        traceStore: FileAccessTraceStore
    ) {
        self.process = process
        self.volumes = volumes
        self.traceStore = traceStore
        _monitoredSessions = State(initialValue: process.sessions)
        _monitoredVolumes = State(initialValue: volumes)
    }

    var body: some View {
        Group {
            if tracedPath != nil {
                FileAccessTraceView(
                    store: traceStore,
                    contextProcessName: process.localizedDisplayName,
                    onBack: {
                        tracePreparationTask?.cancel()
                        pendingTracePath = nil
                        tracePreparationError = nil
                        traceStore.endEphemeralSession()
                        traceStore.removeTarget()
                        tracedPath = nil
                    }
                )
            } else {
                VStack(spacing: 0) {
                    fileActivityHeader
                    Divider()
                    fileActivityContent
                }
            }
        }
        .task(id: volumeTopology) {
            monitoredVolumes = volumes
            rebindRows(to: volumes)
            let lease = await FileChangeWatcher.shared.beginSession(volumes: volumes)
            await refreshLoop()
            await FileChangeWatcher.shared.endSession(lease)
        }
        .onChange(of: process.sessions, initial: true) { _, sessions in
            monitoredSessions = sessions
            traceStore.setProcessSessions(sessions)
        }
        .onChange(of: rows, initial: true) { _, _ in
            scheduleVisibleRowsUpdate()
        }
        .onChange(of: filter) { _, _ in
            scheduleVisibleRowsUpdate(showsProgress: true)
        }
        .onChange(of: sort) { _, _ in
            scheduleVisibleRowsUpdate(showsProgress: true)
        }
        .onChange(of: searchText) { _, _ in
            scheduleVisibleRowsUpdate(debounce: true, showsProgress: true)
        }
        .onDisappear {
            visibleRowsTask?.cancel()
            tracePreparationTask?.cancel()
        }
    }

    private var fileActivityHeader: some View {
        VStack(alignment: .leading, spacing: InstrumentDesign.Spacing.section) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                HStack(spacing: 7) {
                    SectionHeading(
                        "相关位置",
                        subtitle: "当前打开的位置，以及最近 5 分钟观察到修改的位置"
                    )
                    Button { isFileActivityHelpPresented.toggle() } label: {
                        Image(systemName: "questionmark.circle")
                    }
                    .buttonStyle(AppIconButtonStyle(size: 26, isFramed: false))
                    .onHover { if $0 { isFileActivityHelpPresented = true } }
                    .popover(isPresented: $isFileActivityHelpPresented, arrowEdge: .top) {
                        FileActivityExplanationPopover()
                    }
                    .accessibilityLabel(L10n.text("了解文件活动"))
                }
                Spacer(minLength: 10)
                status
                if let snapshot {
                    Text(L10n.date(snapshot.capturedAt, date: .omitted, time: .standard))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                Button { isObservationPaused.toggle() } label: {
                    (isObservationPaused ? InstrumentGlyph.play : .pause).icon(16)
                }
                .buttonStyle(AppIconButtonStyle(size: 30))
                .help(L10n.text(isObservationPaused ? "返回实时" : "暂停实时跟随"))
                .accessibilityLabel(L10n.text(isObservationPaused ? "返回实时" : "暂停实时跟随"))
            }

            HStack(spacing: 0) {
                FileActivityInstrument(
                    title: "位置",
                    value: L10n.number(rows.count),
                    symbol: "folder",
                    color: InstrumentDesign.ColorRole.cpu
                ) {
                    MicroHistogram(
                        values: rowSummary.fileCountHistogram,
                        accent: InstrumentDesign.ColorRole.cpu
                    )
                }
                .frame(maxWidth: .infinity)
                Divider().frame(height: 46).padding(.horizontal, 12)
                FileActivityInstrument(
                    title: "可写",
                    value: L10n.number(rowSummary.writableCount),
                    symbol: "pencil.line",
                    color: InstrumentDesign.ColorRole.write
                ) {
                    SegmentedEnergyMeter(
                        fraction: rows.isEmpty
                            ? 0
                            : Double(rowSummary.writableCount) / Double(rows.count),
                        color: InstrumentDesign.ColorRole.write,
                        segments: 12
                    )
                }
                .frame(maxWidth: .infinity)
                Divider().frame(height: 46).padding(.horizontal, 12)
                FileActivityInstrument(
                    title: "打开文件",
                    value: L10n.number(rowSummary.openFileCount),
                    symbol: "doc.on.doc",
                    color: InstrumentDesign.ColorRole.read
                ) {
                    MicroHistogram(
                        values: rowSummary.fileCountHistogram,
                        accent: InstrumentDesign.ColorRole.read
                    )
                }
                .frame(maxWidth: .infinity)
                Divider().frame(height: 46).padding(.horizontal, 12)
                FileActivityInstrument(
                    title: "最近 5 分钟修改",
                    value: L10n.number(rowSummary.changedCount),
                    symbol: "clock.arrow.circlepath",
                    color: InstrumentDesign.ColorRole.memory
                ) {
                    SegmentedEnergyMeter(
                        fraction: rows.isEmpty
                            ? 0
                            : Double(rowSummary.changedCount) / Double(rows.count),
                        color: InstrumentDesign.ColorRole.memory,
                        segments: 12
                    )
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .glassSurface(padding: 0)

            HStack(spacing: 10) {
                observationSummary
                Spacer(minLength: 8)
                if traceStore.selection != nil { traceSessionShortcut }
            }
        }
        .padding(.horizontal, InstrumentDesign.Spacing.page)
        .padding(.vertical, InstrumentDesign.Spacing.section)
    }

    private var traceSessionShortcut: some View {
        Button {
            tracedPath = traceStore.selection?.url.path
        } label: {
            HStack(spacing: 10) {
                Image(systemName: traceStore.isRunning ? "scope" : "clock.arrow.circlepath")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(traceStore.isRunning ? Color.green : Color.accentColor)
                    .frame(width: 30, height: 30)
                    .background(
                        (traceStore.isRunning ? Color.green : Color.accentColor).opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text(traceStore.isRunning ? "目录追踪正在运行" : "目录读写追踪"))
                        .font(.callout.weight(.semibold))
                    Text(traceStore.selection?.privatePath ?? "")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 12)
                Text(L10n.text("查看追踪"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.accentColor.opacity(0.045))
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.accentColor).frame(width: 3)
        }
        .accessibilityHint(L10n.text("打开当前目录的读写追踪详情"))
    }

    @ViewBuilder
    private var observationSummary: some View {
        if fileChangesUnavailable {
            Label(L10n.text("当前卷无法观察最近变化"), systemImage: "eye.slash")
        } else if let observedSince = fileChangesObservedSince {
            Label(
                L10n.format(
                    "自 %@ 开始观察",
                    L10n.date(observedSince, date: .omitted, time: .standard)
                ),
                systemImage: "eye"
            )
        } else {
            Label(L10n.text("正在建立变化基线"), systemImage: "clock")
        }
    }

    @ViewBuilder
    private var fileActivityContent: some View {
        if snapshot == nil {
            fileWorkspaceSkeleton
        } else if rows.isEmpty {
            emptyOrUnavailable
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            fileWorkspace
        }
    }

    private var volumeTopology: String {
        volumes
            .map {
                "\($0.id):\($0.name):\($0.mountPath):\($0.isLocal):\($0.isWritable):\($0.hasStableIdentity)"
            }
            .sorted()
            .joined(separator: ",")
    }

    @ViewBuilder
    private var status: some View {
        if let snapshot {
            switch snapshot.state {
            case .complete:
                EvidenceLabel(text: "本次扫描完整", symbol: "checkmark.circle")
            case .partial:
                Label(partialStatus(snapshot), systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(InstrumentInk.caution)
            case .processEnded:
                EvidenceLabel(text: "应用已经结束，保留最后一次结果", symbol: "clock.badge.xmark")
            case .unavailable:
                EvidenceLabel(
                    text: snapshot.permissionLimited
                        ? "未能读取任何位置；部分路径受保护或进程不可见"
                        : "当前无法读取文件位置",
                    symbol: "eye.slash"
                )
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.text("正在扫描当前打开的位置…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var fileWorkspace: some View {
        GeometryReader { geometry in
            if geometry.size.width >= 720 {
                HStack(spacing: 0) {
                    locationBrowser
                        .frame(width: fileBrowserWidth(for: geometry.size.width))
                    Divider()
                    locationDetail
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    locationBrowser
                        .frame(height: min(300, max(230, geometry.size.height * 0.42)))
                    Divider()
                    locationDetail
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .glassSurface(padding: 0)
    }

    private func fileBrowserWidth(for availableWidth: CGFloat) -> CGFloat {
        min(390, max(320, availableWidth * 0.36))
    }

    private var locationBrowser: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    InstrumentGlyph.search.icon(15)
                        .foregroundStyle(.secondary)
                    TextField(L10n.text("筛选位置"), text: $searchText)
                        .textFieldStyle(.plain)
                    if isUpdatingVisibleRows {
                        ProgressView()
                            .controlSize(.mini)
                            .help(L10n.text("正在更新筛选结果"))
                            .accessibilityLabel(L10n.text("正在更新筛选结果"))
                    }
                    Menu {
                        Picker(L10n.text("排序"), selection: $sort) {
                            ForEach(FileActivitySort.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .frame(width: 26, height: 26)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(L10n.text("排序"))
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.42))
                .overlay {
                    RoundedRectangle(cornerRadius: InstrumentDesign.Radius.control)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: InstrumentDesign.Stroke.hairline)
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))

                FileActivityFilterControl(selection: $filter)
            }
            .padding(12)

            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleRows) { row in
                        Button {
                            selectedPath = row.id
                            tracePreparationError = nil
                        } label: {
                            FileLocationRow(
                                row: row,
                                path: displayPath(row.path),
                                access: row.isCurrentlyOpen
                                    ? accessDescription(row.modes)
                                    : L10n.text("当前未打开"),
                                isWritable: isWritable(row),
                                isSelected: selectedPath == row.id,
                                isTraceRunning: isActiveTraceTarget(row) && traceStore.isRunning
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            fileLocationActions(row)
                        }
                        Divider().padding(.leading, 48)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(InstrumentDesign.Palette.sidebarTint.opacity(0.42))
    }

    @ViewBuilder
    private var locationDetail: some View {
        if let selectedRow {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: isWritable(selectedRow) ? "folder.badge.gearshape" : "folder.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(isWritable(selectedRow) ? Color.orange : Color.blue)
                            .frame(width: 48, height: 48)
                            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: InstrumentDesign.Radius.icon))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(selectedRow.displayName)
                                .font(.system(size: 20, weight: .semibold))
                                .textSelection(.enabled)
                            Text(displayPath(selectedRow.path))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 12)
                        Button {
                            openTrace(selectedRow)
                        } label: {
                            if pendingTracePath == selectedRow.path {
                                HStack(spacing: 7) {
                                    ProgressView().controlSize(.small)
                                    Text(L10n.text("正在开始"))
                                }
                            } else {
                                Label(
                                    L10n.text(isActiveTraceTarget(selectedRow) ? "查看追踪" : "追踪此目录"),
                                    systemImage: "scope"
                                )
                            }
                        }
                        .buttonStyle(AppActionButtonStyle(kind: .primary, size: .compact))
                        .disabled(
                            !canOpenTrace(selectedRow)
                                || pendingTracePath == selectedRow.path
                        )
                        .help(L10n.text(
                            canOpenTrace(selectedRow)
                                ? "查看此目录内具体的请求读写、活跃文件和访问应用"
                                : "请先停止当前目录的追踪"
                        ))
                        StatusNotice(messages: [tracePreparationError].compactMap { $0 }, tint: .red)
                        Button {
                            copyPath(selectedRow.path)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(AppIconButtonStyle(size: 30))
                        .help(L10n.text("复制路径"))
                        Button {
                            revealInFinder(selectedRow.path)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(AppIconButtonStyle(size: 30))
                        .help(L10n.text("在 Finder 中显示"))
                    }

                    Divider()

                    Grid(alignment: .leading, horizontalSpacing: 34, verticalSpacing: 12) {
                        locationMetadataRow(
                            selectedRow.isCurrentlyOpen ? "打开方式" : "状态",
                            selectedRow.isCurrentlyOpen
                                ? accessDescription(selectedRow.modes)
                                : L10n.text("当前未打开")
                        )
                        locationMetadataRow("打开文件", L10n.number(selectedRow.fileCount))
                        locationMetadataRow("所在卷", selectedRow.volumeName)
                        if let tracked = selectedTrackedLocation {
                            locationMetadataRow(
                                "首次观察",
                                L10n.date(tracked.firstObservedAt, date: .omitted, time: .standard)
                            )
                            locationMetadataRow(
                                "最后活动",
                                L10n.date(
                                    selectedRow.lastChangedAt ?? tracked.lastSeenOpenAt,
                                    date: .omitted,
                                    time: .standard
                                )
                            )
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text(L10n.text("修改记录"))
                            .font(.headline)
                        FileChangeEvidenceBand(
                            lastChangedAt: selectedRow.lastChangedAt,
                            observationStatus: selectedRow.changeObservationStatus,
                            hasGap: fileChangesHaveGap,
                            hasBaseline: fileChangesObservedSince != nil
                        )
                    }
                }
                .padding(22)
                .frame(maxWidth: 760, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ContentUnavailableView(
                L10n.text("选择一个位置"),
                systemImage: "folder"
            )
        }
    }

    private var fileWorkspaceSkeleton: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 5)
                    .frame(height: 32)
                    .padding(12)
                Divider()
                ForEach(0..<5, id: \.self) { _ in
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 6).frame(width: 30, height: 30)
                        VStack(alignment: .leading, spacing: 7) {
                            RoundedRectangle(cornerRadius: 3).frame(width: 150, height: 11)
                            RoundedRectangle(cornerRadius: 3).frame(width: 220, height: 9)
                        }
                        Spacer()
                    }
                    .padding(12)
                    Divider().padding(.leading, 48)
                }
                Spacer()
            }
            .frame(width: 350)
            Divider()
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 7).frame(width: 42, height: 42)
                    VStack(alignment: .leading, spacing: 8) {
                        RoundedRectangle(cornerRadius: 3).frame(width: 180, height: 13)
                        RoundedRectangle(cornerRadius: 3).frame(width: 300, height: 10)
                    }
                }
                Divider()
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 3).frame(width: 280, height: 12)
                }
                Spacer()
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .foregroundStyle(Color.secondary.opacity(0.09))
        .accessibilityHidden(true)
    }

    @MainActor
    private func scheduleVisibleRowsUpdate(
        debounce: Bool = false,
        showsProgress: Bool = false
    ) {
        visibleRowsTask?.cancel()
        isUpdatingVisibleRows = showsProgress || isUpdatingVisibleRows || visibleRows.isEmpty
        let sourceRows = rows
        let requestedFilter = filter
        let requestedSort = sort
        let requestedSearch = searchText

        visibleRowsTask = Task { @MainActor in
            await Task.yield()
            if debounce {
                do {
                    try await Task.sleep(for: .milliseconds(90))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let nextRows = await Task.detached(priority: .userInitiated) {
                Self.makeVisibleRows(
                    sourceRows,
                    filter: requestedFilter,
                    sort: requestedSort,
                    searchText: requestedSearch
                )
            }.value
            guard !Task.isCancelled else { return }

            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                visibleRows = nextRows
                if let selectedPath, nextRows.contains(where: { $0.id == selectedPath }) {
                    self.selectedPath = selectedPath
                } else {
                    selectedPath = nextRows.first?.id
                }
                isUpdatingVisibleRows = false
            }
        }
    }

    nonisolated private static func makeVisibleRows(
        _ rows: [FileAccessDirectory],
        filter: FileActivityFilter,
        sort: FileActivitySort,
        searchText: String
    ) -> [FileAccessDirectory] {
        let searched = rows.filter { row in
            searchText.isEmpty
                || row.displayName.localizedCaseInsensitiveContains(searchText)
                || row.path.localizedCaseInsensitiveContains(searchText)
                || row.volumeName.localizedCaseInsensitiveContains(searchText)
        }
        return searched.filter { row in
            switch filter {
            case .all: true
            case .writable:
                row.modes.contains(.writeOnly) || row.modes.contains(.readWrite)
            case .changed: row.lastChangedAt != nil
            }
        }
        .sorted { lhs, rhs in
            switch sort {
            case .name:
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            case .fileCount:
                return lhs.fileCount == rhs.fileCount
                    ? lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
                    : lhs.fileCount > rhs.fileCount
            case .recentChange:
                if lhs.lastChangedAt == rhs.lastChangedAt {
                    return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
                }
                return (lhs.lastChangedAt ?? .distantPast) > (rhs.lastChangedAt ?? .distantPast)
            }
        }
    }

    private var selectedRow: FileAccessDirectory? {
        guard let selectedPath else { return visibleRows.first }
        return visibleRows.first { $0.id == selectedPath }
    }

    private var selectedTrackedLocation: TrackedFileLocation? {
        guard let selectedRow else { return nil }
        return trackedLocations[selectedRow.path]
    }

    private func isWritable(_ row: FileAccessDirectory) -> Bool {
        row.modes.contains(.writeOnly) || row.modes.contains(.readWrite)
    }

    private func locationMetadataRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(L10n.text(title))
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .leading)
            Text(value)
                .font(.system(.body, design: .monospaced, weight: .medium))
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func fileLocationActions(_ row: FileAccessDirectory) -> some View {
        Button {
            openTrace(row)
        } label: {
            Label(L10n.text("追踪此目录"), systemImage: "scope")
        }
        .disabled(!canOpenTrace(row))
        Divider()
        Button {
            revealInFinder(row.path)
        } label: {
            Label(L10n.text("在 Finder 中显示"), systemImage: "folder")
        }
        Button {
            copyPath(row.path)
        } label: {
            Label(L10n.text("复制路径"), systemImage: "doc.on.doc")
        }
    }

    private func revealInFinder(_ path: String) {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    private func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    private func canOpenTrace(_ row: FileAccessDirectory) -> Bool {
        !traceStore.isRunning || isActiveTraceTarget(row)
    }

    private func isActiveTraceTarget(_ row: FileAccessDirectory) -> Bool {
        traceStore.selection?.url.standardizedFileURL.path
            == URL(fileURLWithPath: row.path).standardizedFileURL.path
    }

    private func openTrace(_ row: FileAccessDirectory) {
        selectedPath = row.id
        tracePreparationError = nil
        guard canOpenTrace(row) else {
            return
        }
        let url = URL(fileURLWithPath: row.path, isDirectory: true).standardizedFileURL
        let isExistingTarget = isActiveTraceTarget(row)
        if isExistingTarget {
            pendingTracePath = nil
            tracedPath = url.path
            return
        }

        tracePreparationTask?.cancel()
        pendingTracePath = row.path
        tracePreparationTask = Task { @MainActor in
            await Task.yield()
            do {
                let preparedSelection = try await Task.detached(priority: .userInitiated) {
                    try FileAccessTraceSelection.make(url: url)
                }.value
                guard !Task.isCancelled, pendingTracePath == row.path else { return }
                traceStore.select(preparedSelection)
                guard traceStore.selection?.url.standardizedFileURL.path == url.path else {
                    pendingTracePath = nil
                    return
                }
                tracedPath = url.path
                pendingTracePath = nil
            } catch is CancellationError {
                if pendingTracePath == row.path { pendingTracePath = nil }
            } catch {
                guard !Task.isCancelled, pendingTracePath == row.path else { return }
                traceStore.reportSelectionPreparationFailure()
                tracePreparationError = L10n.text("无法读取所选位置的信息")
                pendingTracePath = nil
            }
        }
    }

    @ViewBuilder
    private var emptyOrUnavailable: some View {
        switch snapshot?.state {
        case .complete:
            ContentUnavailableView(
                L10n.text("当前没有观察到普通文件"),
                systemImage: "doc",
                description: Text(L10n.text("应用可能暂时空闲、使用内存映射，或尚未打开文件。"))
            )
        case .processEnded:
            ContentUnavailableView(L10n.text("应用已经结束"), systemImage: "clock.badge.xmark")
        default:
            ContentUnavailableView(
                L10n.text("当前无法读取文件位置"),
                systemImage: "eye.slash",
                description: Text(L10n.text(
                    snapshot?.permissionLimited == true
                        ? "未能读取任何位置；部分路径受保护或进程不可见"
                        : "基础 CPU、磁盘与网络监控仍然可用。"
                ))
            )
        }
    }

    private func refreshLoop() async {
        while !Task.isCancelled {
            if isObservationPaused {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                continue
            }
            let sessions = monitoredSessions
            let next: OpenFileSnapshot
            if sessions.isEmpty {
                let previous = snapshot
                next = OpenFileSnapshot(
                    capturedAt: Date(),
                    records: [],
                    state: .processEnded,
                    observedVnodeCount: 0,
                    unreadableCount: 0,
                    sampledProcessCount: 0,
                    requestedProcessCount: previous?.requestedProcessCount ?? 0,
                    permissionLimited: false,
                    budgetLimited: false
                )
            } else {
                next = await OpenFileSampler.shared.sample(sessions: sessions)
            }

            let currentVolumes = monitoredVolumes
            let currentRows = await Task.detached(priority: .utility) {
                Self.buildRows(snapshot: next, volumes: currentVolumes)
            }.value
            let previousTrackedLocations = trackedLocations
            let trackingCandidates = await Task.detached(priority: .utility) {
                Self.makeTrackingCandidates(
                    currentRows: currentRows,
                    previousTrackedLocations: previousTrackedLocations,
                    capturedAt: next.capturedAt
                )
            }.value
            let changes = await FileChangeWatcher.shared.recentChanges(
                for: Array(trackingCandidates.keys)
            )
            let projection = await Task.detached(priority: .utility) {
                Self.makeRefreshProjection(
                    currentRows: currentRows,
                    trackingCandidates: trackingCandidates,
                    changes: changes,
                    capturedAt: next.capturedAt,
                    volumes: currentVolumes
                )
            }.value
            guard !Task.isCancelled else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if next.state == .processEnded, let previous = snapshot {
                    snapshot = OpenFileSnapshot(
                        capturedAt: previous.capturedAt,
                        records: previous.records,
                        state: .processEnded,
                        observedVnodeCount: previous.observedVnodeCount,
                        unreadableCount: previous.unreadableCount,
                        sampledProcessCount: 0,
                        requestedProcessCount: next.requestedProcessCount,
                        permissionLimited: next.permissionLimited,
                        budgetLimited: next.budgetLimited
                    )
                } else {
                    snapshot = next
                }
                trackedLocations = projection.trackedLocations
                rows = projection.rows
                rowSummary = projection.summary
                fileChangesHaveGap = changes.hasCoverageGap
                fileChangesObservedSince = changes.observedSince
                fileChangesUnavailable = projection.changesUnavailable
            }
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
        }
    }

    nonisolated private static func makeTrackingCandidates(
        currentRows: [FileAccessDirectory],
        previousTrackedLocations: [String: TrackedFileLocation],
        capturedAt: Date
    ) -> [String: TrackedFileLocation] {
        let currentPaths = Set(currentRows.map(\.path))
        let trackingCutoff = capturedAt.addingTimeInterval(-FileChangeWatcher.recentChangeWindow)
        var candidates = previousTrackedLocations.filter { path, tracked in
            let retainedChange = RecentFileChangeRetention.retainedTimestamp(
                previous: tracked.row.lastChangedAt,
                observed: nil,
                now: capturedAt
            )
            return currentPaths.contains(path)
                || tracked.lastSeenOpenAt >= trackingCutoff
                || retainedChange != nil
        }
        for row in currentRows {
            let existing = candidates[row.path]
            candidates[row.path] = TrackedFileLocation(
                row: existing?.row ?? row,
                firstObservedAt: existing?.firstObservedAt ?? capturedAt,
                lastSeenOpenAt: capturedAt
            )
        }
        return candidates
    }

    nonisolated private static func makeRefreshProjection(
        currentRows: [FileAccessDirectory],
        trackingCandidates: [String: TrackedFileLocation],
        changes: FileChangeLookup,
        capturedAt: Date,
        volumes: [VolumeInfo]
    ) -> FileActivityRefreshProjection {
        let currentRowsByPath = Dictionary(uniqueKeysWithValues: currentRows.map { ($0.path, $0) })
        var updatedTrackedLocations = trackingCandidates
        let nextRows = trackingCandidates.values.compactMap { tracked -> FileAccessDirectory? in
            let currentRow = currentRowsByPath[tracked.row.path]
            let lastChangedAt = RecentFileChangeRetention.retainedTimestamp(
                previous: tracked.row.lastChangedAt,
                observed: changes.latestByPath[tracked.row.path],
                now: capturedAt
            )
            guard currentRow != nil || lastChangedAt != nil else { return nil }
            let row = rebindingVolume(currentRow ?? tracked.row, volumes: volumes)
            return FileAccessDirectory(
                path: row.path,
                displayName: row.displayName,
                volumeName: row.volumeName,
                modes: row.modes,
                fileCount: currentRow?.fileCount ?? 0,
                lastChangedAt: lastChangedAt,
                changeObservationStatus: changes.statusByPath[row.path] ?? .unavailable,
                isCurrentlyOpen: currentRow != nil
            )
        }
        for row in nextRows {
            guard let tracked = updatedTrackedLocations[row.path] else { continue }
            updatedTrackedLocations[row.path] = TrackedFileLocation(
                row: row,
                firstObservedAt: tracked.firstObservedAt,
                lastSeenOpenAt: tracked.lastSeenOpenAt
            )
        }
        return FileActivityRefreshProjection(
            rows: nextRows,
            trackedLocations: updatedTrackedLocations,
            changesUnavailable: !nextRows.isEmpty && nextRows.allSatisfy {
                $0.changeObservationStatus == .unavailable
            },
            summary: makeRowSummary(nextRows)
        )
    }

    nonisolated private static func makeRowSummary(
        _ rows: [FileAccessDirectory]
    ) -> FileActivityRowSummary {
        var writableCount = 0
        var changedCount = 0
        var openFileCount = 0
        var fileCountHistogram: [Double] = []
        fileCountHistogram.reserveCapacity(rows.count)
        for row in rows {
            if row.modes.contains(.writeOnly) || row.modes.contains(.readWrite) {
                writableCount += 1
            }
            if row.lastChangedAt != nil { changedCount += 1 }
            openFileCount += row.fileCount
            fileCountHistogram.append(Double(row.fileCount))
        }
        return FileActivityRowSummary(
            writableCount: writableCount,
            changedCount: changedCount,
            openFileCount: openFileCount,
            fileCountHistogram: fileCountHistogram
        )
    }

    nonisolated private static func buildRows(
        snapshot: OpenFileSnapshot,
        volumes: [VolumeInfo]
    ) -> [FileAccessDirectory] {
        struct Accumulator {
            var modes: Set<OpenFileAccessMode> = []
            var identities: Set<String> = []
        }
        var grouped: [String: Accumulator] = [:]
        for record in snapshot.records where record.accessMode != .eventOnly {
            let directory = record.isDirectory
                ? record.path
                : URL(fileURLWithPath: record.path).deletingLastPathComponent().path
            var value = grouped[directory, default: Accumulator()]
            value.modes.insert(record.accessMode)
            value.identities.insert("\(record.device):\(record.inode)")
            grouped[directory] = value
        }
        return grouped.map { path, value in
            let volume = VolumePathResolver.bestMatch(for: path, in: volumes)
            return FileAccessDirectory(
                path: path,
                displayName: URL(fileURLWithPath: path).lastPathComponent.isEmpty
                    ? (volume?.name ?? path)
                    : URL(fileURLWithPath: path).lastPathComponent,
                volumeName: volume?.name ?? L10n.text("未知卷"),
                modes: value.modes,
                fileCount: value.identities.count,
                lastChangedAt: nil,
                changeObservationStatus: .unavailable,
                isCurrentlyOpen: true
            )
        }
        .sorted {
            if $0.fileCount != $1.fileCount { return $0.fileCount > $1.fileCount }
            return $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
    }

    private func rebindRows(to volumes: [VolumeInfo]) {
        guard !volumes.isEmpty else { return }
        rows = rows.map { Self.rebindingVolume($0, volumes: volumes) }
        trackedLocations = trackedLocations.mapValues { tracked in
            TrackedFileLocation(
                row: Self.rebindingVolume(tracked.row, volumes: volumes),
                firstObservedAt: tracked.firstObservedAt,
                lastSeenOpenAt: tracked.lastSeenOpenAt
            )
        }
    }

    nonisolated private static func rebindingVolume(
        _ row: FileAccessDirectory,
        volumes: [VolumeInfo]
    ) -> FileAccessDirectory {
        guard let volume = VolumePathResolver.bestMatch(for: row.path, in: volumes) else {
            return row
        }
        return FileAccessDirectory(
            path: row.path,
            displayName: row.displayName,
            volumeName: volume.name,
            modes: row.modes,
            fileCount: row.fileCount,
            lastChangedAt: row.lastChangedAt,
            changeObservationStatus: row.changeObservationStatus,
            isCurrentlyOpen: row.isCurrentlyOpen
        )
    }

    private func partialStatus(_ snapshot: OpenFileSnapshot) -> String {
        if snapshot.permissionLimited {
            return rows.isEmpty
                ? L10n.text("未能读取任何位置；部分路径受保护或进程不可见")
                : L10n.text("已显示可读取的位置；部分受保护路径不可见")
        }
        if snapshot.budgetLimited {
            return L10n.text("位置较多，当前只显示部分结果")
        }
        return L10n.text("部分文件在扫描时已经关闭")
    }

    private func accessDescription(_ modes: Set<OpenFileAccessMode>) -> String {
        if modes.contains(.readWrite) { return L10n.text("读写") }
        if modes.contains(.writeOnly) && modes.contains(.readOnly) {
            return L10n.text("只读与可写")
        }
        if modes.contains(.writeOnly) { return L10n.text("可写") }
        if modes.contains(.readOnly) { return L10n.text("只读") }
        return L10n.text("未知")
    }

    private func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }
}

private struct FileActivityInstrument<Visualization: View>: View {
    let title: String
    let value: String
    let symbol: String
    let color: Color
    @ViewBuilder let visualization: () -> Visualization

    init(
        title: String,
        value: String,
        symbol: String,
        color: Color,
        @ViewBuilder visualization: @escaping () -> Visualization
    ) {
        self.title = title
        self.value = value
        self.symbol = symbol
        self.color = color
        self.visualization = visualization
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Text(L10n.text(title))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                Spacer(minLength: 4)
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(color.opacity(0.88))
                    .accessibilityHidden(true)
            }
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(value)
                    .font(.system(size: 28, weight: .light, design: .default))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)
                visualization()
                    .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 34, alignment: .center)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.text(title))
        .accessibilityValue(value)
    }
}

private struct FileActivityMetric: View {
    let title: String
    let value: String
    let symbol: String
    let color: Color

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 28, height: 28)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 1) {
                Text(value)
                    .font(.system(.body, design: .monospaced, weight: .semibold))
                    .monospacedDigit()
                Text(L10n.text(title))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct FileActivityFilterControl: View {
    @Binding var selection: FileActivityFilter

    var body: some View {
        HStack(spacing: 2) {
            ForEach(FileActivityFilter.allCases) { option in
                Button {
                    selection = option
                } label: {
                    Text(option.title)
                        .font(.system(size: 12, weight: selection == option ? .medium : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .frame(maxWidth: .infinity, minHeight: 29)
                        .foregroundStyle(selection == option ? .primary : .secondary)
                        .background {
                            RoundedRectangle(cornerRadius: InstrumentDesign.Radius.control)
                                .fill(selection == option ? Color.primary.opacity(0.13) : .clear)
                                .overlay {
                                    if selection == option {
                                        RoundedRectangle(cornerRadius: InstrumentDesign.Radius.control)
                                            .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.5)
                                    }
                                }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
        .padding(2)
        .background {
            RoundedRectangle(cornerRadius: InstrumentDesign.Radius.control)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.48))
                .overlay {
                    RoundedRectangle(cornerRadius: InstrumentDesign.Radius.control)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: InstrumentDesign.Stroke.hairline)
                }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("位置筛选"))
    }
}

private struct FileActivityExplanationPopover: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L10n.text("文件活动如何统计"), systemImage: "questionmark.circle.fill")
                .font(.headline)

            explanationRow(
                "应用当前打开的位置会实时更新。",
                symbol: "folder"
            )
            explanationRow(
                "观察到修改后，即使文件已经关闭，该位置仍会保留 5 分钟。",
                symbol: "clock.arrow.circlepath"
            )
            explanationRow(
                "修改来自 macOS 文件系统事件，无法确认一定由此应用造成。",
                symbol: "info.circle"
            )
        }
        .padding(14)
        .frame(width: 330, alignment: .leading)
    }

    private func explanationRow(_ text: String, symbol: String) -> some View {
        Label {
            Text(L10n.text(text))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}

private struct FileLocationRow: View {
    let row: FileAccessDirectory
    let path: String
    let access: String
    let isWritable: Bool
    let isSelected: Bool
    let isTraceRunning: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: row.isCurrentlyOpen
                ? (isWritable ? "folder.badge.gearshape" : "folder")
                : "clock.arrow.circlepath")
                .font(.body.weight(.medium))
                .foregroundStyle(
                    row.isCurrentlyOpen
                        ? (isWritable ? Color.orange : Color.blue)
                        : Color.purple
                )
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(access)
                    Text("·")
                    Text(L10n.format("%d 个文件", row.fileCount))
                    Text("·")
                    Text(row.volumeName)
                        .lineLimit(1)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if isTraceRunning {
                Label(L10n.text("追踪中"), systemImage: "scope")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.green)
                    .lineLimit(1)
            } else if let lastChangedAt = row.lastChangedAt {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(L10n.format(
                        "修改于 %@",
                        L10n.date(lastChangedAt, date: .omitted, time: .standard)
                    ))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(.purple)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 72)
        .background(isSelected ? Color.accentColor.opacity(0.11) : .clear)
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle().fill(Color.accentColor).frame(width: 3)
            }
        }
        .contentShape(Rectangle())
    }
}

private struct FileChangeEvidenceBand: View {
    let lastChangedAt: Date?
    let observationStatus: FileChangeObservationStatus
    let hasGap: Bool
    let hasBaseline: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 30, height: 30)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.body.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .background(color.opacity(0.055))
        .overlay(alignment: .leading) {
            Rectangle().fill(color).frame(width: 3)
        }
    }

    private var title: String {
        if lastChangedAt != nil { return L10n.text("观察到修改") }
        if observationStatus == .unavailable { return L10n.text("无法观察此位置") }
        if hasGap || hasBaseline { return L10n.text("没有观察到修改") }
        return L10n.text("正在开始观察")
    }

    private var detail: String {
        if let lastChangedAt {
            return L10n.format(
                "最近一次 %@，但无法确认是否由此应用造成",
                L10n.date(lastChangedAt, date: .omitted, time: .standard)
            )
        }
        if observationStatus == .unavailable {
            return L10n.text("系统暂时无法获取这个位置的修改记录")
        }
        if hasGap {
            return L10n.text("已观察的时段内没有修改记录；部分时段没有数据")
        }
        if hasBaseline {
            return L10n.text("观察期间没有发现这个位置被修改")
        }
        return L10n.text("稍后会显示这个位置是否发生修改")
    }

    private var symbol: String {
        if lastChangedAt != nil { return "clock.arrow.circlepath" }
        if observationStatus == .unavailable { return "eye.slash" }
        if hasGap { return "exclamationmark.triangle" }
        if hasBaseline { return "checkmark" }
        return "clock"
    }

    private var color: Color {
        if lastChangedAt != nil { return .purple }
        if hasGap { return .orange }
        return .secondary
    }
}

struct ProcessDetailWindowRoot: View {
    let store: MonitorStore
    let coordinator: ProcessDetailWindowCoordinator
    let presentation: ProcessDetailPresentation
    let traceActivityRegistry: TraceActivityRegistry

    var body: some View {
        ProcessDetailSheet(
            store: store,
            presentation: presentation,
            traceActivityRegistry: traceActivityRegistry
        )
        .frame(minWidth: 780, minHeight: 560)
        .navigationTitle(presentation.process.localizedDisplayName)
        .background {
            ProcessDetailWindowRegistration(
                processID: presentation.id,
                coordinator: coordinator
            )
        }
    }
}

private struct ProcessDetailWindowRegistration: NSViewRepresentable {
    let processID: ProcessActivity.ID
    let coordinator: ProcessDetailWindowCoordinator

    func makeNSView(context: Context) -> RegistrationView {
        RegistrationView(processID: processID, coordinator: coordinator)
    }

    func updateNSView(_ nsView: RegistrationView, context: Context) {
        nsView.processID = processID
        nsView.coordinator = coordinator
        nsView.registerWindow()
    }

    final class RegistrationView: NSView {
        var processID: ProcessActivity.ID
        weak var coordinator: ProcessDetailWindowCoordinator?

        init(
            processID: ProcessActivity.ID,
            coordinator: ProcessDetailWindowCoordinator
        ) {
            self.processID = processID
            self.coordinator = coordinator
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            registerWindow()
        }

        func registerWindow() {
            guard let window else { return }
            coordinator?.register(window, for: processID)
        }
    }
}
