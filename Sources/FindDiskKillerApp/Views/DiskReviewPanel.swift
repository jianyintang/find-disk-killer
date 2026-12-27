import AppKit
import FindDiskKillerCore
import SwiftUI

extension DiskReviewRange {
    var label: String {
        switch self {
        case .live: L10n.text("实时")
        case .tenMinutes: L10n.text("10 分钟")
        case .today: L10n.text("今天")
        case .week: L10n.text("7 天")
        case .month: L10n.text("30 天")
        }
    }
}

@MainActor @Observable
final class DiskReviewSession {
    var range: DiskReviewRange = .live {
        didSet {
            guard range != oldValue else { return }
            resetSelection()
            if range.isHistory { metric = .throughput }
            archive = nil
            failed = false
            loading = false
        }
    }
    var device: ReviewDevice? { didSet { volumeID = nil; resetSelection() } }
    var metric: ReviewMetric = .throughput {
        didSet {
            if metric != oldValue, metric == .space || oldValue == .space { alignSelection() }
        }
    }
    var volumeID: VolumeSample.Identity? { didSet { resetSelection() } }
    var archive: DiskReview?
    var loading = false
    var failed = false
    private(set) var selection: ClosedRange<Int>?
    private(set) var frozen: DiskReview?
    private(set) var frozenPlot: ReviewPlot?
    private(set) var unavailableSelection = false

    func selectedVolume(in volumes: [VolumeSeries], end: Date) -> VolumeSeries? {
        if let volumeID { return volumes.first { $0.id == volumeID } }
        return volumes.first { $0.rows.last?.disk.end == end } ?? volumes.first
    }

    // Never reuse an index from the device timeline on a shorter volume timeline.
    // A missing baseline must not destroy the selection on the original graph.
    private func alignSelection() {
        guard let selected = selection, let report = frozen, let previous = frozenPlot else { return }
        if unavailableSelection { unavailableSelection = false; return }
        let rows: [DiskInterval]
        if metric == .space {
            let volumes = report.volumes.filter { device == nil || $0.device == device?.id }
            rows = selectedVolume(in: volumes, end: report.end)?.rows.map { $0.disk } ?? []
        } else { rows = report.intervals(for: device?.id) }
        let source = previous.rows[selected]
        guard let first = rows.firstIndex(where: { $0.start == source.first?.start }),
              first + source.count <= rows.count,
              zip(source, rows[first...]).allSatisfy({ $0.start == $1.start && $0.end == $1.end }) else {
            unavailableSelection = true
            return
        }
        frozenPlot = ReviewPlot(rows: rows, range: range, end: report.end)
        selection = first...(first + source.count - 1)
    }

    func select(_ span: ClosedRange<Int>?, report: DiskReview, plot: ReviewPlot) {
        guard let span else { resetSelection(); return }
        if frozen == nil { frozen = report; frozenPlot = plot }
        selection = span
    }

    func resetSelection() { frozen = nil; frozenPlot = nil; selection = nil; unavailableSelection = false }
}

struct DiskReviewPanel: View {
    let store: MonitorStore
    let history: HistoryModel
    var preparing = false
    var openMap: (() -> Void)?
    @State var session = DiskReviewSession()
    @State private var observer = UUID()
    private var device: ReviewDevice? { session.device }
    private var range: DiskReviewRange { session.range }
    @State private var refresh = 0
    @Environment(\.isCachedPageActive) private var active
    @Environment(\.instrumentReduceMotion) private var reduced

    private struct Request: Equatable {
        let range: DiskReviewRange
        let revision: Int
        let active: Bool
        let cleared: Int
    }

    var body: some View {
        @Bindable var session = session
        let request = Request(range: range, revision: refresh, active: active, cleared: history.clearRevision)
        let watching = active && !preparing && session.metric == .space && !range.isHistory
        let report = session.frozen ?? (range.isHistory ? session.archive : (active && !preparing ? liveReport : nil))
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                deviceMenu(report)
                Spacer(minLength: 0)
                PageSegments(title: "分析周期", selection: $session.range, values: DiskReviewRange.allCases) { $0.label }
                .frame(minWidth: 300, idealWidth: 316, maxWidth: 336).layoutPriority(1)
                if range.isHistory {
                    Button { session.resetSelection(); refresh &+= 1 } label: { InstrumentGlyph.refresh.icon(16) }
                        .buttonStyle(AppIconButtonStyle(size: 28))
                        .disabled(session.loading).help(L10n.text("刷新分析")).accessibilityLabel(L10n.text("刷新分析"))
                }
            }
            if !range.isHistory {
                PageSegments(title: "磁盘指标", selection: $session.metric, values: ReviewMetric.allCases) { $0.label }
                    .frame(maxWidth: 510)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let report {
                if session.unavailableSelection {
                    VStack(spacing: 12) {
                        Text(L10n.text("当前指标缺少选区内的完整采样。切回原指标可继续查看选区。"))
                        Button(L10n.text("返回实时")) { session.resetSelection() }
                    }.font(.callout).frame(maxWidth: .infinity, minHeight: 269)
                } else if session.metric == .space {
                    spaceContent(report)
                } else {
                    reviewContent(report, volume: nil)
                }
            } else {
                ReviewPlaceholder(failed: session.failed, live: !range.isHistory)
            }
            if session.archive != nil && (session.loading || session.failed) {
                Text(L10n.text(session.failed ? "刷新失败，保留上次结果" : "正在刷新历史记录"))
                    .font(.caption).foregroundStyle(InstrumentInk.secondary)
            }
        }
        .glassSurface(padding: 16)
        .animation(reduced ? nil : .easeInOut(duration: 0.16), value: ChartKey(range: range, device: device?.id))
        .onChange(of: watching, initial: true) { _, enabled in store.observeSpace(observer, enabled: enabled) }
        .onAppear { store.observeSpace(observer, enabled: watching) }
        .onDisappear { store.observeSpace(observer, enabled: false) }
        .task(id: request) {
            guard request.active, request.range.isHistory else { return }
            session.loading = true
            session.failed = false
            do {
                guard let db = history.database else { throw CocoaError(.fileReadUnknown) }
                let result = try await db.diskReview(range: request.range)
                try Task.checkCancellation()
                guard request.range == range, request.cleared == history.clearRevision else { return }
                session.archive = result
            } catch {
                guard !Task.isCancelled else { return }
                session.failed = true
            }
            session.loading = false
        }
        .onChange(of: history.clearRevision) { _, _ in
            session.archive = nil
            if range.isHistory { session.device = nil }
        }
        .onChange(of: store.reviewGeneration) { _, _ in if !range.isHistory { session.volumeID = nil; session.resetSelection() } }
    }

    @ViewBuilder private func spaceContent(_ report: DiskReview) -> some View {
        let volumes = report.volumes.filter { device == nil || $0.device == device?.id }
        let volume = session.selectedVolume(in: volumes, end: report.end)
        if !volumes.isEmpty {
            Menu {
                ForEach(volumes) { item in
                    Button { session.volumeID = item.id } label: {
                        Label(volumeTitle(item, report), systemImage: item.id == volume?.id ? "checkmark" : "externaldrive")
                    }
                }
            } label: {
                Text(volume.map { volumeTitle($0, report) } ?? L10n.text("选择卷")).lineLimit(1).truncationMode(.middle)
            }.menuStyle(.borderlessButton).frame(maxWidth: .infinity, alignment: .leading)
        }
        if let volume {
            reviewContent(report, volume: volume)
        } else {
            Text(L10n.text("仅在此视图观测本地可写卷。需要两次连续采样，无法确认物理设备的卷不会显示。"))
                .font(.callout).foregroundStyle(InstrumentInk.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 269)
        }
    }

    private func volumeTitle(_ item: VolumeSeries, _ report: DiskReview) -> String {
        let name = report.devices.first { $0.id == item.device }?.name ?? "—"
        let last = item.rows.last?.disk.end
        let suffix = last == report.end ? "" : " · " + L10n.text("采样缺口")
        return item.name + " · " + item.bsdName + "  /  " + name + suffix
    }

    private func reviewContent(_ report: DiskReview, volume: VolumeSeries?) -> some View {
        let target = volume?.device ?? device?.id
        let plot = session.frozenPlot ?? ReviewPlot(rows: volume?.rows.map(\.disk) ?? report.intervals(for: target),
                                                   range: range, end: report.end)
        return ReviewChart(report: report, plot: plot, deviceID: target, range: range,
                           selection: Binding(get: { session.selection }, set: { next in
                               let freeze = next != nil && session.frozen == nil && !range.isHistory
                               session.select(next, report: freeze ? store.includingSpace(in: report, range: range) : report, plot: plot)
                           }), store: store, history: history, metric: session.metric, volume: volume, openMap: openMap)
            .id(ChartKey(range: range, device: target, volume: volume?.id))
            .transition(.opacity)
    }

    private struct ChartKey: Hashable {
        let range: DiskReviewRange
        let device: String?
        var volume: VolumeSample.Identity? = nil
    }

    private var liveReport: DiskReview {
        _ = store.sampleRevision
        return store.diskReview(range: range, includeSpace: session.metric == .space)
    }

    private func deviceMenu(_ report: DiskReview?) -> some View {
        let available = report?.devices ?? []
        let selected = available.first { $0.id == device?.id } ?? device
        var names = Dictionary(grouping: available, by: \.name).mapValues(\.count)
        let absentID = selected.flatMap { item in available.contains { $0.id == item.id } ? nil : item.id }
        if absentID != nil, let selected { names[selected.name, default: 0] += 1 }
        func title(_ item: ReviewDevice) -> String {
            if names[item.name, default: 0] > 1 || item.id == absentID {
                return item.name + " · " + L10n.date(item.lastSeen, date: .numeric, time: .shortened)
                    + " · " + String(item.id.prefix(5))
            }
            if let bsd = item.bsdName { return item.name + " · " + bsd }
            return item.name
        }
        let label = selected.map(title) ?? L10n.text("全部物理磁盘")
        return Menu {
            Button { session.device = nil } label: {
                Label(L10n.text("全部物理磁盘"), systemImage: selected == nil ? "checkmark" : "internaldrive")
            }
            Divider()
            ForEach(available) { item in
                Button { session.device = item } label: {
                    Label(title(item), systemImage: item.id == selected?.id ? "checkmark" : "externaldrive")
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "internaldrive")
                Text(label).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
            }.font(.system(size: 14, weight: .semibold))
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .frame(minWidth: 92, idealWidth: 230, maxWidth: 320, alignment: .leading)
        .help(label).accessibilityLabel(label)
    }
}

private struct ReviewPlaceholder: View {
    let failed: Bool
    let live: Bool
    private var message: String { L10n.text(live ? "等待物理磁盘采样" : (failed ? "无法读取历史分析" : "正在加载历史分析")) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                ForEach(0..<3, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 7) {
                        Capsule().frame(width: 58, height: 10)
                        Capsule().frame(width: 94, height: 20)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.frame(height: 52)
            RoundedRectangle(cornerRadius: 8).frame(height: 169)
            Capsule().frame(width: 148, height: 12).frame(height: 24)
            if !live && !failed {
                Color.clear.frame(minHeight: 0, idealHeight: 100, maxHeight: 100)
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 12) {
                            Divider()
                            HStack {
                                Capsule().frame(width: 84, height: 14)
                                Spacer()
                                RoundedRectangle(cornerRadius: 9).frame(maxWidth: 340, maxHeight: 32)
                            }.frame(height: 32)
                            Capsule().frame(width: 220, height: 12)
                        }
                    }.clipped()
            }
        }.foregroundStyle(InstrumentInk.track)
            .overlay { Text(message).font(.callout) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(message)
    }
}

/// Snap to real intervals rather than interpolating bytes at a cursor position.
struct ReviewPlot {
    let rows: [DiskInterval]
    let start: Date
    let duration: Double
    let peak: Double
    private let sums: [(UInt64, UInt64, UInt64, Int)]
    private let operationSums: [(reads: Double, writes: Double, seconds: Double)]
    private let frequencyPeak: Double
    private let sizePeak: Double
    private let writePeak: Double

    init(rows: [DiskInterval], range: DiskReviewRange, end: Date) {
        self.rows = rows
        let cutoff = range.start(endingAt: end)
        start = min(cutoff, rows.first?.start ?? cutoff)
        duration = max(1, end.timeIntervalSince(start))
        var read: UInt64 = 0, write: UInt64 = 0, operations: UInt64 = 0
        var missing = 0
        var totals = [(read, write, operations, missing)]
        var counts = [(0.0, 0.0, 0.0)]
        var high = 0.0, frequency = 0.0, size = 0.0, writeHigh = 0.0
        totals.reserveCapacity(rows.count + 1)
        if !range.isHistory { counts.reserveCapacity(rows.count + 1) }
        for row in rows {
            read += min(row.read, UInt64.max - read)
            write += min(row.write, UInt64.max - write)
            operations += min(row.operations ?? 0, UInt64.max - operations)
            if row.readOperations == nil || row.writeOperations == nil { missing += 1 }
            totals.append((read, write, operations, missing))
            let width = max(0.001, row.end.timeIntervalSince(row.start))
            high = max(high, Double(max(row.read, row.write)) / width)
            if !range.isHistory {
                let previous = counts[counts.count - 1]
                let reads = Double(row.readOperations ?? 0), writes = Double(row.writeOperations ?? 0)
                let seconds = row.observedSeconds ?? width
                counts.append((previous.0 + reads, previous.1 + writes, previous.2 + seconds))
                if seconds > 0 { frequency = max(frequency, max(reads, writes) / seconds) }
                if reads > 0 { size = max(size, Double(row.read) / reads) }
                if writes > 0 { size = max(size, Double(row.write) / writes) }
                writeHigh = max(writeHigh, Double(row.write) / width)
            }
        }
        peak = max(1, high * 1.08)
        sums = totals
        operationSums = counts
        frequencyPeak = max(1, frequency * 1.08)
        sizePeak = max(1, size * 1.08)
        writePeak = max(1, writeHigh * 1.08)
    }

    func peak(for metric: ReviewMetric) -> Double {
        switch metric {
        case .throughput: peak
        case .frequency: frequencyPeak
        case .size: sizePeak
        case .space: writePeak
        }
    }

    func operationValues(_ span: ClosedRange<Int>?, metric: ReviewMetric) -> (read: Double?, write: Double?, count: UInt64)? {
        let lo = span?.lowerBound ?? 0, hi = (span?.upperBound ?? (rows.count - 1)) + 1
        guard lo < hi, hi < operationSums.count, sums[lo].3 == sums[hi].3 else { return nil }
        let a = operationSums[lo], b = operationSums[hi]
        let seconds = b.seconds - a.seconds
        guard seconds > 0 else { return nil }
        let totals = totals(span)
        func value(_ bytes: UInt64, _ operations: Double) -> Double? {
            if metric == .size { return operations > 0 ? Double(bytes) / operations : nil }
            return operations / seconds
        }
        return (value(totals.0, b.reads - a.reads), value(totals.1, b.writes - a.writes), totals.2)
    }

    func totals(_ range: ClosedRange<Int>?) -> (UInt64, UInt64, UInt64) {
        let base = sums[range?.lowerBound ?? 0]
        let end = sums[range.map { $0.upperBound + 1 } ?? rows.count]
        return (end.0 - base.0, end.1 - base.1, end.2 - base.2)
    }

    func x(_ date: Date) -> CGFloat { max(0, min(1, date.timeIntervalSince(start) / duration)) }

    /// Include enough complete, contiguous samples for a five-second window.
    /// A longer sampling period cannot provide a five-second measurement.
    func recentRates(end: Date) -> (seconds: Double, read: Double, write: Double, span: ClosedRange<Int>)? {
        guard rows.last?.end == end else { return nil }
        var boundary = end, read = 0.0, write = 0.0, seconds = 0.0
        var first = rows.count
        for row in rows.reversed() {
            guard row.end == boundary, row.start < row.end else { break }
            boundary = row.start
            first -= 1
            seconds += row.observedSeconds ?? row.end.timeIntervalSince(row.start)
            read += Double(row.read)
            write += Double(row.write)
            if seconds >= 4.95 { break }
        }
        guard seconds > 0 else { return nil }
        return (seconds, read / seconds, write / seconds, first...(rows.count - 1))
    }

    func index(at fraction: Double) -> Int? {
        let date = start.addingTimeInterval(duration * min(1, max(0, fraction)))
        var lo = 0, hi = rows.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if rows[mid].end < date { lo = mid + 1 } else { hi = mid }
        }
        guard rows.indices.contains(lo), rows[lo].start.timeIntervalSince(date) < 0.015 else { return nil }
        return lo
    }
}

struct ReviewChart: View {
    let report: DiskReview
    let plot: ReviewPlot
    let deviceID: String?
    let range: DiskReviewRange
    @Binding var selection: ClosedRange<Int>?
    let store: MonitorStore
    let history: HistoryModel
    var metric: ReviewMetric = .throughput
    var volume: VolumeSeries?
    var openMap: (() -> Void)?
    @FocusState private var focused: Bool
    @Environment(\.isCachedPageActive) private var active
    private struct SelectionRequest: Equatable {
        let span: ClosedRange<Int>
        let end: Date
        let active: Bool
    }
    @State private var presented: SelectionRequest?
    @State private var comparison: [DiskComparison] = []
    @Environment(\.instrumentReduceMotion) private var reduced
    @State private var writers: [ConcurrentWriter]?
    @State private var writerError = false
    @State private var anchor: Int?
    @State private var cursor: Int?
    @State private var hover: CGFloat?

    var body: some View {
        let span = selection.flatMap { plot.rows.indices.contains($0.upperBound) ? $0 : nil }
        let totals = plot.totals(span)
        let hasData = !plot.rows.isEmpty
        let live = range == .live && span == nil
        let shown = span.map { plot.rows[$0] } ?? plot.rows[...]
        let space = volume.flatMap { data in
            guard let a = shown.first, let b = shown.last else { return nil as SpaceSummary? }
            return data.summary(from: a.start, to: b.end)
        }
        let rates = live && store.isDiskAvailable ? plot.recentRates(end: report.end) : nil
        let window = rates.map { L10n.duration(seconds: max(1, $0.seconds.rounded())) }
        let throughputRead = rates.map { ByteRateFormatter.rate($0.read) } ?? (!live && hasData ? ByteRateFormatter.bytes(totals.0) : "—")
        let throughputWrite = rates.map { ByteRateFormatter.rate($0.write) } ?? (!live && hasData ? ByteRateFormatter.bytes(totals.1) : "—")
        let operations = metric == .size || metric == .frequency
        let op = live && rates == nil ? nil : plot.operationValues(rates?.span ?? span, metric: metric)
        let read = operations ? metric.display(op?.read) : throughputRead
        let write = operations ? metric.display(op?.write) : throughputWrite
        let spaceWrite = space == nil ? "—" : ByteRateFormatter.bytes(totals.1)
        let change = space.map { signedSpace($0.change) } ?? "—"
        let available = span.map { volume?.rows[$0.upperBound].after } ?? volume?.rows.last?.after
        let free = available.map { ByteRateFormatter.bytes($0.magnitude) } ?? "—"
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                if metric == .space {
                    valueBlock(L10n.text("区间写入"), spaceWrite, InstrumentInk.positive)
                    Divider().frame(height: 32)
                    valueBlock(L10n.text("可用空间变化"), change, InstrumentInk.accent)
                    Divider().frame(height: 32)
                    valueBlock(L10n.text("期末可用"), free, nil)
                } else {
                    let readTitle = operations ? L10n.text(metric == .size ? "平均每次读取" : "每秒读取次数") :
                        window.map { L10n.format("读取 · 最近 %@", $0) } ?? L10n.text(live ? "读取速率" : "区间读取")
                    let writeTitle = operations ? L10n.text(metric == .size ? "平均每次写入" : "每秒写入次数") :
                        window.map { L10n.format("写入 · 最近 %@", $0) } ?? L10n.text(live ? "写入速率" : "区间写入")
                    valueBlock(readTitle, read, .secondary)
                    Divider().frame(height: 32)
                    valueBlock(writeTitle, write, InstrumentInk.positive)
                    Divider().frame(height: 32)
                    if range.isHistory {
                        valueBlock(L10n.text("有记录的时段"), hasData ? L10n.number(shown.count) : "—", nil)
                    } else {
                        let title = window.map { L10n.format("操作次数 · 最近 %@", $0) } ?? L10n.text("区间操作次数")
                        valueBlock(title, op.map { L10n.number($0.count) } ?? "—", nil)
                    }
                }
            }.frame(height: 52)
                .id(span != nil).transition(.identity)
            if hasData {
                chart(plot, span: span)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(metric.label)
                    .accessibilityValue(status(plot, span) + " · " + (metric == .space ? L10n.format("写入 %@，可用空间变化 %@", spaceWrite, change) : L10n.format("%@，读取 %@，写入 %@", range.label, read, write)))
                    .accessibilityHint(L10n.text("用左右键查看相邻时段，按住 Shift 扩展选区，按 Esc 返回。"))
                    .accessibilityAdjustableAction { direction in
                        step(direction == .increment ? 1 : -1, extend: false, count: plot.rows.count)
                    }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "chart.xyaxis.line").font(.system(size: 26)).foregroundStyle(InstrumentInk.secondary)
                    Text(emptyMessage).font(.callout).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity).frame(height: 169)
            }
            HStack(spacing: 8) {
                if hasData {
                    Text(status(plot, span)).lineLimit(1).minimumScaleFactor(0.75).monospacedDigit()
                }
                if range.isHistory && report.unresolved > 0 && span == nil {
                    Label(L10n.format("%d 段缺少分盘明细", report.unresolved), systemImage: "exclamationmark.triangle")
                        .help(L10n.text("缺口保留为空白，不分摊整机读写量。"))
                }
                Spacer(minLength: 0)
                if span != nil {
                    Button { reset() } label: {
                        Label(L10n.text(range.isHistory ? "全部时段" : "返回实时"), systemImage: "arrow.uturn.backward")
                    }.buttonStyle(.borderless).foregroundStyle(InstrumentInk.accent)
                } else if hasData && report.unresolved == 0 {
                    Text(L10n.text("拖选查看区间")).lineLimit(1)
                }
            }.font(.caption).foregroundStyle(InstrumentInk.secondary).frame(height: 24)
            if let volume, !volume.rows.isEmpty {
                SpaceDetails(report: report, volume: volume, interval: span ?? 0...(volume.rows.count - 1),
                             summary: space, openMap: openMap)
            }
            if range.isHistory && hasData {
                Divider()
                HighlightSection(report: report, range: range, deviceID: deviceID, selection: span) { item in
                    anchor = item.span.lowerBound
                    cursor = item.span.upperBound
                    selection = item.span
                    focused = true
                }
            }
            if let span {
                Divider()
                concurrentActivity(plot, span: span).transition(.opacity)
            }
        }
        .animation(reduced ? nil : .easeInOut(duration: 0.15), value: span != nil)
    }

    private var emptyMessage: String {
        if !range.isHistory {
            return L10n.text(deviceID == nil ? "等待物理磁盘采样" : "该磁盘在此期间没有可用采样")
        }
        if report.totals.isEmpty && !history.configuration.isEnabled {
            return L10n.text("没有已保存的记录。可在设置的“数据与隐私”中开启监测历史。")
        }
        return L10n.text("该磁盘在此期间没有可用采样")
    }

    private func valueBlock(_ label: String, _ value: String, _ color: Color?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let color {
                    Path { $0.move(to: CGPoint(x: 0, y: 2)); $0.addLine(to: CGPoint(x: 16, y: 2)) }
                        .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: color == .secondary ? [3, 3] : []))
                        .frame(width: 16, height: 4).accessibilityHidden(true)
                }
                Text(label).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.82)
            }.foregroundStyle(InstrumentInk.secondary)
            Text(value).font(.system(size: 22, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.66).foregroundStyle(InstrumentInk.strong)
                .contentTransition(reduced ? .identity : .numericText())
                .animation(reduced || selection != nil ? nil : .easeOut(duration: 0.17), value: value)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private func timestamp(_ date: Date) -> String {
        L10n.date(date, date: range == .week || range == .month ? .numeric : .omitted,
                  time: range.isHistory ? .shortened : .standard)
    }

    private func status(_ plot: ReviewPlot, _ span: ClosedRange<Int>?) -> String {
        if let span { return timestamp(plot.rows[span.lowerBound].start) + " – " + timestamp(plot.rows[span.upperBound].end) }
        if range.isHistory { return L10n.text("按时段平均吞吐显示，空白处无记录") }
        if !store.isDiskAvailable || plot.rows.last?.end != report.end { return L10n.text("采样缺口") }
        return L10n.format("最近 %@ · 按完整采样显示", L10n.duration(seconds: plot.duration.rounded()))
    }

    private func reset() { presented = nil; comparison = []; selection = nil; anchor = nil; cursor = nil; writers = nil }

    private func step(_ direction: Int, extend: Bool, count: Int) {
        guard count > 0 else { return }
        let current = selection == nil ? nil : (cursor ?? selection?.upperBound)
        let next = current.map { max(0, min(count - 1, $0 + direction)) } ?? (direction < 0 ? count - 1 : 0)
        let origin = extend && selection != nil ? (anchor ?? current ?? next) : next
        anchor = origin
        cursor = next
        selection = min(origin, next)...max(origin, next)
    }

    private func tooltip(_ index: Int, plot: ReviewPlot) -> String {
        let row = plot.rows[index]
        if let volume {
            let time = timestamp(row.start) + " – " + timestamp(row.end)
            return L10n.format("%@ · 写入 %@ · 期末可用 %@", time, metric.display(metric.value(row, writing: true)),
                               ByteRateFormatter.bytes(volume.rows[index].after.magnitude))
        }
        func value(_ writing: Bool) -> String {
            metric.display(metric.value(row, writing: writing))
        }
        return L10n.format("%@，读取 %@，写入 %@", timestamp(row.start), value(false), value(true))
    }

    private func chart(_ plot: ReviewPlot, span: ClosedRange<Int>?) -> some View {
        let peak = plot.peak(for: metric)
        let bounds = volume.map { SpaceScale($0.rows) }
        return VStack(spacing: 7) {
            HStack(spacing: 8) {
                GeometryReader { proxy in
                    ReviewGraph(plot: plot, span: span, metric: metric, peak: peak, volume: volume, scale: bounds)
                        .overlay {
                            if let hover, let index = plot.index(at: hover) {
                                let label = tooltip(index, plot: plot)
                                let x = hover * proxy.size.width
                                Rectangle().fill(InstrumentInk.secondary.opacity(0.55)).frame(width: 1)
                                    .position(x: x, y: proxy.size.height / 2)
                                let width = min(proxy.size.width, volume == nil ? 360 : 410)
                                Text(label).font(.caption).foregroundStyle(InstrumentInk.strong)
                                    .padding(.horizontal, 8).frame(width: width, height: 27)
                                    .background(InstrumentInk.canvas, in: RoundedRectangle(cornerRadius: 7))
                                    .overlay { RoundedRectangle(cornerRadius: 7).stroke(InstrumentInk.separator, lineWidth: 1) }
                                    .position(x: max(width / 2, min(proxy.size.width - width / 2, x)), y: 15)
                            }
                        }
                        .overlay {
                            ReviewPointer(hover: { hover = $0 }, select: { from, to in
                                guard let start = plot.index(at: from), let end = plot.index(at: to) else { return }
                                focused = true
                                anchor = start
                                cursor = end
                                selection = min(start, end)...max(start, end)
                            })
                        }
                }
                VStack(alignment: .trailing) {
                    Text(metric.display(peak))
                    Spacer()
                    if let bounds {
                        Text(metric.display(0))
                        Divider()
                        Text(signedSpace(bounds.upper - bounds.initial))
                        Spacer()
                        Text(signedSpace(bounds.lower - bounds.initial))
                    } else {
                        Text(metric.display(peak / 2))
                        Spacer()
                        Text(metric.display(0))
                    }
                }.frame(width: 84, alignment: .trailing)
                    .help(volume == nil ? metric.label : L10n.text("下图纵轴表示相对图中首次观测的可用空间变化。"))
            }
            HStack {
                Text(timestamp(plot.start))
                Spacer()
                Text(timestamp(plot.start.addingTimeInterval(plot.duration / 2)))
                Spacer()
                Text(timestamp(report.end))
            }.padding(.trailing, 92)
        }
        .font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundStyle(InstrumentInk.secondary)
        .lineLimit(1).minimumScaleFactor(0.75).frame(height: 169)
        .inspectionFocus($focused)
        .overlay(alignment: .bottomTrailing) {
            // Use the empty corner between the axes, away from the newest samples.
            if focused && span == nil && hover == nil { ChartKeyboardHint() }
        }
        .onAppear {
            if let span {
                anchor = span.lowerBound
                cursor = span.upperBound
                focused = true
            }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .escape]) { key in
            if key.key == .escape { reset() }
            else { step(key.key == .leftArrow ? -1 : 1, extend: key.modifiers.contains(.shift), count: plot.rows.count) }
            return .handled
        }
    }

    private func concurrentActivity(_ plot: ReviewPlot, span: ClosedRange<Int>) -> some View {
        let request = SelectionRequest(span: span, end: report.end, active: active)
        return VStack(alignment: .leading, spacing: 6) {
            if presented == request, !comparison.isEmpty { DeviceComparisonView(rows: comparison, deviceID: deviceID) }
            Text(L10n.text("同期应用写入 · 所有磁盘")).font(.callout.weight(.semibold))
            Text(L10n.text(range.isHistory ? "仅列出保留的应用明细，部分时段可能缺失。无法据此确认目标磁盘。" : "进程写入计数可能不完整，无法据此确认目标磁盘。"))
                .font(.caption).foregroundStyle(InstrumentInk.secondary)
            if presented == request, let writers {
                if writers.isEmpty {
                    Text(L10n.text(writerError ? "无法读取历史分析" : "没有可用的同期写入明细")).font(.callout)
                }
                ForEach(writers) { item in
                    HStack {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(ByteRateFormatter.bytes(item.bytes)).monospacedDigit()
                    }.font(.callout)
                }
            } else {
                Text(L10n.text("正在核对同期活动")).font(.callout).foregroundStyle(InstrumentInk.secondary)
            }
        }
        .frame(minHeight: 112, alignment: .topLeading)
        .task(id: request) {
            guard request.active else { return }
            presented = request
            writers = nil
            comparison = []
            writerError = false
            do {
                try await Task.sleep(for: .milliseconds(105))
                let chosen = plot.rows[span], snapshot = report, archive = range.isHistory
                let worker = Task.detached(priority: .userInitiated) { try snapshot.compare(chosen, historical: archive) }
                let pairs = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                comparison = pairs
                let rows = Array(chosen)
                let result: [ConcurrentWriter]
                if range.isHistory { result = try await history.database?.concurrentWriters(in: rows) ?? [] }
                else { result = await store.concurrentWriters(in: rows) }
                try Task.checkCancellation()
                writers = result
            } catch {
                guard !Task.isCancelled else { return }
                writerError = true
                writers = []
            }
        }
    }
}

private struct SpaceScale {
    let initial: Int64
    let lower: Int64
    let upper: Int64
    init(_ rows: [SpaceInterval]) {
        initial = rows.first?.before ?? 0
        lower = rows.reduce(Int64.max) { min($0, $1.before, $1.after) }
        upper = rows.reduce(Int64.min) { max($0, $1.before, $1.after) }
    }

    func y(_ bytes: Int64, height: CGFloat) -> CGFloat {
        guard upper > lower else { return 0.75 * height }
        return 0.55 * height + 0.43 * height * CGFloat(upper - bytes) / CGFloat(upper - lower)
    }
}

private struct ReviewGraph: View {
    let plot: ReviewPlot
    let span: ClosedRange<Int>?
    let metric: ReviewMetric
    let peak: Double
    let volume: VolumeSeries?
    let scale: SpaceScale?

    var body: some View {
        Canvas { context, size in
            let height = max(1, size.height - 4)
            for i in 0...4 {
                let y = 2 + CGFloat(i) * height / 4
                var guide = Path()
                guide.move(to: .init(x: 0, y: y))
                guide.addLine(to: .init(x: size.width, y: y))
                context.stroke(guide, with: .color(InstrumentInk.secondary.opacity(0.18)), lineWidth: 0.65)
            }
            if let span {
                let x = plot.x(plot.rows[span.lowerBound].start) * size.width
                let end = plot.x(plot.rows[span.upperBound].end) * size.width
                let rect = CGRect(x: x, y: 0, width: max(2, end - x), height: size.height)
                context.fill(Path(rect), with: .color(InstrumentInk.accent.opacity(0.12)))
                for edge in [x, end] {
                    context.fill(Path(CGRect(x: edge, y: 0, width: 1, height: size.height)), with: .color(InstrumentInk.accent))
                }
            }
            if let volume, let scale {
                var line = Path()
                for row in volume.rows {
                    line.move(to: CGPoint(x: plot.x(row.disk.start) * size.width, y: scale.y(row.before, height: height)))
                    line.addLine(to: CGPoint(x: plot.x(row.disk.end) * size.width, y: scale.y(row.after, height: height)))
                }
                context.stroke(line, with: .color(InstrumentInk.accent), lineWidth: 1.7)
            }
            let chartHeight = volume == nil ? height : height * 0.47
            for writing in [false, true] where writing || volume == nil {
                let tint = writing ? InstrumentInk.positive : InstrumentInk.secondary
                var path = Path(), fill = Path()
                var prior: DiskInterval?
                for row in plot.rows {
                    guard let rate = metric.value(row, writing: writing) else { prior = nil; continue }
                    let y = 2 + chartHeight * (1 - rate / peak)
                    let x = plot.x(row.start) * size.width, end = plot.x(row.end) * size.width
                    if let prior, row.start == prior.end {
                        path.addLine(to: CGPoint(x: x, y: y))
                    } else {
                        path.move(to: CGPoint(x: x, y: y))
                    }
                    path.addLine(to: CGPoint(x: end, y: y))
                    if writing { fill.addRect(CGRect(x: x, y: y, width: end - x, height: chartHeight + 2 - y)) }
                    prior = row
                }
                if writing { context.fill(fill, with: .color(tint.opacity(0.09))) }
                context.stroke(path, with: .color(tint), style: StrokeStyle(lineWidth: writing ? 1.8 : 1.4,
                    lineCap: .round, lineJoin: .round, dash: writing ? [] : [4, 3]))
            }
        }
        .clipped()
    }
}

/// Use the same AppKit tracking surface for first clicks, drags and pointer inspection.
/// Scrolling and keyboard focus stay with the enclosing SwiftUI chart.
private struct ReviewPointer: NSViewRepresentable {
    let hover: (CGFloat?) -> Void
    let select: (CGFloat, CGFloat) -> Void
    func makeNSView(context: Context) -> ReviewPointerView { ReviewPointerView() }
    func updateNSView(_ view: ReviewPointerView, context: Context) {
        view.hover = hover
        view.select = select
    }
}

final class ReviewPointerView: NSView {
    var hover: ((CGFloat?) -> Void)?
    var select: ((CGFloat, CGFloat) -> Void)?
    private var origin: CGFloat?
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    private func fraction(_ event: NSEvent) -> CGFloat {
        min(1, max(0, convert(event.locationInWindow, from: nil).x / max(1, bounds.width)))
    }
    override func mouseMoved(with event: NSEvent) { if origin == nil { hover?(fraction(event)) } }
    override func mouseExited(with event: NSEvent) { hover?(nil) }
    override func mouseDown(with event: NSEvent) {
        hover?(nil)
        let x = fraction(event)
        origin = x
        select?(x, x)
    }
    override func mouseDragged(with event: NSEvent) {
        if let origin { select?(origin, fraction(event)) }
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        origin = nil
    }
}
