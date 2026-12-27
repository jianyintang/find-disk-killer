import FindDiskKillerCore
import SwiftUI

// Timing and operation sizes are computed from the same intervals as the graph.
enum ReviewMetric: CaseIterable, Sendable {
    case throughput, frequency, size, space

    var label: String {
        switch self {
        case .throughput: L10n.text("吞吐量")
        case .frequency: L10n.text("每秒操作")
        case .size: L10n.text("平均大小")
        case .space: L10n.text("空间变化")
        }
    }

    func display(_ value: Double?) -> String {
        guard let value else { return "—" }
        switch self {
        case .frequency: return L10n.format("%@ 次/秒", L10n.decimal(value, fractionDigits: value > 0 && value < 10 ? 2 : 0))
        case .size: return ByteRateFormatter.approximateBytes(value)
        default: return ByteRateFormatter.rate(value)
        }
    }

    func value(_ row: DiskInterval, writing: Bool) -> Double? {
        let bytes = Double(writing ? row.write : row.read)
        let seconds = row.end.timeIntervalSince(row.start)
        if self == .throughput || self == .space { return seconds > 0 ? bytes / seconds : nil }
        guard let operations = writing ? row.writeOperations : row.readOperations else { return nil }
        if self == .size { return operations == 0 ? nil : bytes / Double(operations) }
        let observed = row.observedSeconds ?? seconds
        return observed > 0 ? Double(operations) / observed : nil
    }

}

extension DiskRanking {
    var title: String {
        switch self {
        case .reads: L10n.text("读取最多")
        case .writes: L10n.text("写入最多")
        case .sustainedWrites: L10n.text("持续写入")
        }
    }
}

struct HighlightSection: View {
    let report: DiskReview
    let range: DiskReviewRange
    let deviceID: String?
    let selection: ClosedRange<Int>?
    let choose: (DiskHighlight) -> Void
    @State private var ranking = DiskRanking.writes
    @Environment(\.isCachedPageActive) private var active
    private struct Request: Equatable {
        let end: Date
        let ranking: DiskRanking
        let active: Bool
    }
    @State private var output: (Request, DiskHighlights)?

    private func emptyReason(_ result: DiskHighlights) -> String {
        if result.qualified == 0 { return L10n.text("没有满足观测条件的完整时段") }
        if !result.hasActivity { return L10n.text(ranking == .reads ? "合格时段内没有读取" : "合格时段内没有写入") }
        let minimum = ranking == .sustainedWrites ? 8 : result.windowSeconds / range.step
        if result.qualified < minimum { return L10n.format("至少需要 %@ 个合格时段", L10n.number(minimum)) }
        return L10n.text("没有满足条件的连续活动")
    }

    var body: some View {
        let request = Request(end: report.end, ranking: ranking, active: active)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.text("重点时段")).font(.headline)
                Spacer()
                PageSegments(title: "时段排序", selection: $ranking, values: DiskRanking.allCases) { $0.title }
                    .frame(maxWidth: 340)
            }
            if let (key, result) = output, key == request {
                let duration = L10n.duration(seconds: Double(result.windowSeconds))
                let step = L10n.duration(seconds: Double(range.step))
                let coverage = L10n.format("每格 %@ · 系统观测合格 %@ / %@ · 占比按合格总量计算", step, L10n.number(result.qualified), L10n.number(result.expected))
                Text(ranking == .sustainedWrites ? coverage : L10n.format("每段 %@", duration) + "  ·  " + coverage)
                    .help(L10n.text("系统观测时长为标称时长的 95% 至 105%，且分盘合计与整机一致。占比仅以合格时段的同向总量为分母。"))
                        .font(.caption).foregroundStyle(InstrumentInk.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if ranking == .sustainedWrites {
                    Text(L10n.text("至少 8 个合格时段，连续 3 段或以上达到非零写入量的第 75 百分位。") +
                         (result.threshold.map { "  ·  " + L10n.format("每格至少 %@", ByteRateFormatter.bytes($0)) } ?? ""))
                        .font(.caption).foregroundStyle(InstrumentInk.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                if result.rows.isEmpty {
                    Text(emptyReason(result))
                        .font(.callout).foregroundStyle(InstrumentInk.secondary).frame(minHeight: 36)
                }
                ForEach(result.rows) { row in
                    let selected = selection == row.span
                    let time = L10n.date(row.start, date: range == .today ? .omitted : .numeric, time: .shortened) + " – " +
                        L10n.date(row.end, date: Calendar.current.isDate(row.start, inSameDayAs: row.end) ? .omitted : .numeric, time: .shortened)
                    let amount = ByteRateFormatter.bytes(row.bytes)
                    let share = L10n.percent(row.share, fractionDigits: 1)
                    Button { choose(row) } label: {
                        HStack(spacing: 10) {
                            Text(time).lineLimit(1).minimumScaleFactor(0.72).frame(width: range == .today ? 136 : 234, alignment: .leading)
                                .help(time)
                            GeometryReader { geo in
                                Capsule().fill(InstrumentInk.track).overlay(alignment: .leading) {
                                    Capsule().fill(ranking == .reads ? InstrumentInk.secondary : InstrumentInk.positive)
                                        .frame(width: geo.size.width * CGFloat(row.share))
                                }
                            }.frame(minWidth: 20, maxWidth: .infinity, minHeight: 5, maxHeight: 5).accessibilityHidden(true)
                            Text(amount).frame(width: 90, alignment: .trailing)
                            Text(share).foregroundStyle(InstrumentInk.secondary).frame(width: 60, alignment: .trailing)
                            Image(systemName: selected ? "checkmark.circle.fill" : "chevron.right")
                                .foregroundStyle(InstrumentInk.accent).frame(width: 16).accessibilityHidden(true)
                        }.font(.callout).monospacedDigit().padding(.horizontal, 8).frame(height: 30)
                            .background(selected ? InstrumentInk.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityLabel([time, ranking.title, amount, L10n.format("占合格记录 %@", share)].joined(separator: " · "))
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Capsule().fill(InstrumentInk.track).frame(width: 220, height: 12).accessibilityHidden(true)
                    Text(L10n.text("正在分析重点时段")).font(.callout).foregroundStyle(InstrumentInk.secondary).frame(height: 36)
                }
            }
        }
        .task(id: request) {
            guard request.active else { return }
            let mode = request.ranking
            let snapshot = report, target = deviceID, period = range
            let worker = Task.detached(priority: .userInitiated) {
                try snapshot.highlights(for: target, range: period, ranking: mode)
            }
            let result = await withTaskCancellationHandler { try? await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled, let result { output = (request, result) }
        }
    }
}

struct DeviceComparisonView: View {
    let rows: [DiskComparison]
    let deviceID: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(L10n.text("同期物理磁盘")).fontWeight(.semibold)
                Spacer()
                Text(L10n.text("读取")).frame(width: 96, alignment: .trailing)
                Text(L10n.text("写入")).frame(width: 96, alignment: .trailing)
            }.foregroundStyle(InstrumentInk.secondary)
            ForEach(rows) { item in
                let name = item.device.name + " · " + (item.device.bsdName ?? String(item.id.prefix(5)))
                HStack {
                    Text(name).lineLimit(1).truncationMode(.middle).help(name)
                    Spacer()
                    Text(item.read.map(ByteRateFormatter.bytes) ?? "—").frame(width: 96, alignment: .trailing)
                    Text(item.write.map(ByteRateFormatter.bytes) ?? "—").frame(width: 96, alignment: .trailing)
                }.fontWeight(item.id == deviceID ? .semibold : .regular).monospacedDigit().accessibilityElement(children: .combine)
                    .accessibilityLabel(L10n.format("%@，读取 %@，写入 %@", name, item.read.map(ByteRateFormatter.bytes) ?? "—", item.write.map(ByteRateFormatter.bytes) ?? "—"))
            }
            if rows.contains(where: { $0.write == nil }) {
                Text(L10n.text("— 表示选区缺少完整且可核对的观测记录。")).foregroundStyle(InstrumentInk.secondary).font(.caption)
            }
        }.font(.callout)
    }
}

func signedSpace(_ bytes: Int64) -> String {
    (bytes == 0 ? "" : bytes > 0 ? "+" : "−") + ByteRateFormatter.bytes(bytes.magnitude)
}

struct SpaceDetails: View {
    let report: DiskReview
    let volume: VolumeSeries
    let interval: ClosedRange<Int>
    let summary: SpaceSummary?
    let openMap: (() -> Void)?

    var body: some View {
        let start = volume.rows[interval.lowerBound].disk.start
        let end = volume.rows[interval.upperBound].disk.end
        let siblings = report.volumes.filter { $0.device == volume.device && $0.isAPFS }
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                if let summary {
                    Text(L10n.format("最大回落 %@", ByteRateFormatter.bytes(summary.drawdown.magnitude)))
                    Text(L10n.format("回落后最多恢复 %@", ByteRateFormatter.bytes(summary.recovery.magnitude)))
                } else {
                    Text(L10n.text("观测不连续，请选择没有缺口的区间。"))
                }
                Spacer()
                if let openMap { Button(L10n.text("打开空间地图"), action: openMap).buttonStyle(.link) }
            }.font(.callout).monospacedDigit()
            Text(L10n.text("可用空间包含其他任务、共享块和快照的影响。同一容器的可用空间不能相加。"))
                .font(.caption).foregroundStyle(InstrumentInk.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            if !siblings.isEmpty {
                DisclosureGroup {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                        GridRow {
                            Text(L10n.text("卷")).frame(maxWidth: .infinity, alignment: .leading)
                            Text(L10n.text("块写入")).gridColumnAlignment(.trailing)
                            Text(L10n.text("元数据写入")).gridColumnAlignment(.trailing)
                        }.foregroundStyle(InstrumentInk.secondary)
                        ForEach(siblings) { item in
                            let stats = item.summary(from: start, to: end)
                            GridRow {
                                Text(item.name + " · " + item.bsdName).lineLimit(1).truncationMode(.middle)
                                Text(stats?.blockWrites.map(ByteRateFormatter.bytes) ?? "—")
                                Text(stats?.metadataWrites.map(ByteRateFormatter.bytes) ?? "—")
                            }.monospacedDigit().accessibilityElement(children: .combine)
                        }
                    }.padding(.top, 6)
                    Text(L10n.text("卷和设备的统计口径不同，不能相加。— 表示字段缺失或观测中断。"))
                        .font(.caption).foregroundStyle(InstrumentInk.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                } label: { Text(L10n.text("同盘 APFS 卷写入")).fontWeight(.medium) }.font(.callout)
            }
        }
    }
}
