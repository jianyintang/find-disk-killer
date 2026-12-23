import AppKit
import FindDiskKillerCore
import SwiftUI

struct StorageMapDashboardView: View {
    @Binding var scope: StorageMapScope
    @State private var cleanupOnly = false
    @State private var focusedSource: StorageSourceID?
    @State private var revealRequest = 0

    let items: [StorageMapDashboardItem]
    let volumes: [StorageVolumeSnapshot]
    let analyzedBytes: UInt64?
    let entryCount: Int?
    let scannedAt: Date?
    let analysisActivity: StorageMapAnalysisActivity?
    let safeCleanupBytes: UInt64
    let isPresentingLiveResults: Bool
    let errorMessage: String?
    let skippedEntryCount: Int
    let conflictBytes: UInt64
    let safeCleanupBytesBySource: [StorageSourceID: UInt64]
    let isAnalysisRunning: Bool
    let isStopping: Bool
    let canAnalyze: Bool
    let openAvailability: (StorageSourceID) -> StorageSourceResultAccess
    let unavailableMessage: (StorageSourceID, StorageSourceResultAccess) -> String
    let canReanalyze: (StorageSourceID) -> Bool
    let openSource: (StorageSourceID) -> String?
    let reanalyze: (StorageSourceID) -> Void
    let startAnalysis: () -> Void
    let stopAnalysis: () -> Void
    let openSafeCleanup: () -> Void

    private var dashboardData: StorageMapDashboardData {
        StorageMapDashboardData(
            items: items,
            volumes: volumes,
            safeCleanupBytesBySource: safeCleanupBytesBySource
        )
    }

    var body: some View {
        // Build the volume/source projection once per dashboard update. This
        // projection used to be recomputed once for every child of the hero
        // and table, including its sorting and localized title map.
        let data = dashboardData

        GeometryReader { proxy in
            let contentWidth = max(0, proxy.size.width - 40)
            ScrollView {
                dashboardContent(data: data, availableWidth: contentWidth).padding(20)
            }
            .scrollIndicators(.automatic)
            .onChange(of: scope) { _, next in if next != .all { focusedSource = nil } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .background(InstrumentDesign.Palette.canvas)
    }

    private func dashboardContent(
        data: StorageMapDashboardData,
        availableWidth: CGFloat
    ) -> some View {
        let filtered = data.sources.filter { scope.includes($0.family) && (!cleanupOnly || $0.safeCleanupBytes > 0) }
        return VStack(alignment: .leading, spacing: 14) {
            StorageMapDashboardHeader(
                analyzedBytes: analyzedBytes,
                entryCount: entryCount,
                volumeCount: volumes.count,
                scannedAt: scannedAt,
                analysisActivity: analysisActivity,
                safeCleanupBytes: safeCleanupBytes,
                isPresentingLiveResults: isPresentingLiveResults,
                isAnalysisRunning: isAnalysisRunning,
                isStopping: isStopping,
                canAnalyze: canAnalyze,
                startAnalysis: startAnalysis,
                stopAnalysis: stopAnalysis,
                openSafeCleanup: openSafeCleanup
            )

            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.text("统计已识别来源的文件分配空间，不代表整个磁盘的已用空间。"))
                    .foregroundStyle(.secondary)
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
                if skippedEntryCount > 0 {
                    Label(L10n.text("部分位置无法读取，容量可能偏低"), systemImage: "exclamationmark.shield")
                        .foregroundStyle(.orange)
                }
                if conflictBytes > 0 && !isPresentingLiveResults {
                    Label(L10n.format("%@ 共享占用无法唯一归属，已在总量中计入一次。", AgentStorageSizeFormatter.string(conflictBytes)),
                          systemImage: "square.on.square")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)

            let wide = availableWidth >= 744
            let volumeWidth = min(360, max(266, availableWidth * 0.33))
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                              : AnyLayout(VStackLayout(spacing: 16))
            layout {
                StorageComposition(sources: data.sources, totalBytes: analyzedBytes, focused: focusedSource,
                                   width: availableWidth - 40 - (wide ? volumeWidth + 41 : 0)) { id in
                    scope = .all
                    cleanupOnly = false
                    focusedSource = id
                    revealRequest &+= 1
                }.frame(maxWidth: .infinity)
                Divider()
                StorageVolumeSummary(volumes: volumes, titles: data.sourceTitles)
                    .frame(width: wide ? volumeWidth : nil)
            }
            .padding(.horizontal, 20).padding(.vertical, 17)
            .instrumentSurface(elevated: true, tint: InstrumentDesign.ColorRole.diskRead)
            HStack(spacing: 14) {
                StorageSourceScopeControl(scope: $scope)
                Spacer(minLength: 0)
                Toggle(L10n.text("有可清理项"), isOn: Binding(get: { cleanupOnly }, set: {
                    cleanupOnly = $0
                    focusedSource = nil
                })).toggleStyle(.checkbox).fixedSize()
            }
            StorageSourceTable(
                availableWidth: availableWidth,
                sources: filtered,
                focused: focusedSource,
                revealRequest: revealRequest,
                openAvailability: openAvailability,
                unavailableMessage: unavailableMessage,
                canReanalyze: canReanalyze,
                openSource: openSource,
                reanalyze: reanalyze
            )
        }
    }
}

/// Only compare source shares to the total measured for the same scan.
/// Partial source updates may arrive before the new aggregate.
struct StorageCompositionScale {
    let total: UInt64
    let unattributed: UInt64

    init?(total: UInt64?, sourceBytes: some Sequence<UInt64>) {
        guard let total, total > 0 else { return nil }
        var remaining = total
        for bytes in sourceBytes {
            guard bytes <= remaining else { return nil }
            remaining -= bytes
        }
        self.total = total
        unattributed = remaining
    }
}

/// Work in turns from twelve o'clock. The visual gaps do not change the hit
/// intervals or the byte totals. A trailing shared allocation has no action.
struct StorageRingSlice: Identifiable {
    let id: StorageSourceID
    let start, end: Double

    static func make(_ values: [(StorageSourceID, UInt64)], total: UInt64) -> [Self] {
        guard total > 0 else { return [] }
        var cursor: UInt64 = 0
        var result: [Self] = []
        for (id, value) in values where value > 0 {
            guard value <= total - cursor else { return [] }
            let lower = Double(cursor) / Double(total)
            cursor += value
            result.append(Self(id: id, start: lower, end: Double(cursor) / Double(total)))
        }
        return result
    }

    static func hit(_ point: CGPoint, diameter: CGFloat, thickness: CGFloat, in slices: [Self]) -> StorageSourceID? {
        let x = point.x - diameter / 2, y = point.y - diameter / 2
        let distance = hypot(x, y)
        guard distance <= diameter / 2, distance >= diameter / 2 - thickness else { return nil }
        let turn = atan2(x, -y) / (2 * .pi)
        let angle = turn < 0 ? 1 + turn : turn
        return slices.first { $0.start <= angle && angle < $0.end }?.id
    }
}

private struct StorageComposition: View {
    let sources: [StorageMapDashboardSource]
    let totalBytes: UInt64?
    let focused: StorageSourceID?
    let width: CGFloat
    let reveal: (StorageSourceID) -> Void
    @State private var hovered: StorageSourceID?
    @Environment(\.instrumentReduceMotion) private var reduced

    var body: some View {
        let values = sources.filter { $0.bytes > 0 }
        let scale = StorageCompositionScale(total: totalBytes, sourceBytes: values.lazy.map(\.bytes))
        let remainder = scale?.unattributed ?? 0
        let diameter: CGFloat = width >= 535 ? 130 : 110
        let spacing: CGFloat = width >= 535 ? 22 : 14
        let legendWidth = max(0, width - diameter - spacing - 16)
        let columns = legendWidth >= 356 ? 2 : 1
        let active = hovered ?? focused
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("来源占用构成")).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            HStack(spacing: spacing) {
                ring(values, scale: scale, active: active, diameter: diameter)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns), spacing: 3) {
                    ForEach(values) { source in
                        Button { reveal(source.id) } label: {
                            legend(source.title, bytes: source.bytes, color: storageDashboardSourceColor(source.id))
                        }.buttonStyle(SidebarItemStyle(selected: source.id == active, indicator: false))
                            .onHover { inside in
                                if inside { hovered = source.id }
                                else if hovered == source.id { hovered = nil }
                            }
                            .accessibilityAddTraits(source.id == focused ? .isSelected : [])
                            .help(L10n.format("定位 %@ · %@", source.title, AgentStorageSizeFormatter.string(source.bytes)))
                    }
                    if remainder > 0 {
                        legend(L10n.text("未归属"), bytes: remainder, color: .secondary.opacity(0.5))
                            .accessibilityElement(children: .combine)
                    }
                    if values.isEmpty && remainder == 0 {
                        Text(L10n.text("暂无容量数据")).foregroundStyle(.secondary)
                    }
                }.frame(width: legendWidth)
            }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func legend(_ title: String, bytes: UInt64, color: Color) -> some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Text(AgentStorageSizeFormatter.string(bytes)).fontWeight(.medium).monospacedDigit().fixedSize()
        }.font(.system(size: 12)).padding(.horizontal, 7).frame(maxWidth: .infinity).frame(height: 29).contentShape(Rectangle())
    }

    private func ring(_ values: [StorageMapDashboardSource], scale: StorageCompositionScale?,
                      active: StorageSourceID?, diameter: CGFloat) -> some View {
        let slices = StorageRingSlice.make(values.map { ($0.id, $0.bytes) }, total: scale?.total ?? 0)
        let thickness: CGFloat = diameter * 0.124
        let inset = thickness / 2 + 2
        return ZStack {
            Circle().stroke(Color.secondary.opacity(0.15), lineWidth: thickness).padding(inset)
            ForEach(slices) { slice in
                let gap = min((slice.end - slice.start) * 0.06, 0.0025)
                Circle().trim(from: slice.start + gap, to: slice.end - gap)
                    .stroke(storageDashboardSourceColor(slice.id), lineWidth: thickness + (active == slice.id ? 4 : 0))
                    .padding(inset).rotationEffect(.degrees(-90))
                    .opacity(active == nil || active == slice.id ? 1 : 0.55)
                    .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: active)
            }
            VStack(spacing: 2) {
                if let source = values.first(where: { $0.id == active }), let scale {
                    Text(L10n.coverage(Double(source.bytes) / Double(scale.total))).font(.title3.weight(.semibold))
                    Text(source.title).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(L10n.number(values.count)).font(.system(size: 25, weight: .semibold, design: .rounded))
                    Text(L10n.text("来源")).font(.caption).foregroundStyle(.secondary)
                }
            }.monospacedDigit().lineLimit(1).minimumScaleFactor(0.8).frame(width: diameter * 0.65)
        }.frame(width: diameter, height: diameter).contentShape(Circle())
            .onContinuousHover { phase in
                var source: StorageSourceID?
                if case let .active(point) = phase {
                    source = StorageRingSlice.hit(point, diameter: diameter, thickness: thickness + 3, in: slices)
                }
                if hovered != source { hovered = source }
            }
            .onTapGesture { point in
                if let id = StorageRingSlice.hit(point, diameter: diameter, thickness: thickness + 3, in: slices) { reveal(id) }
            }.accessibilityHidden(true)
    }
}

private struct StorageVolumeSummary: View {
    let volumes: [StorageVolumeSnapshot]
    let titles: [StorageSourceID: String]
    @State private var selected: StorageVolumeSnapshot.ID?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("磁盘卷")).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if volumes.isEmpty { Text(L10n.text("暂无容量数据")).foregroundStyle(.secondary) }
            else if volumes.count > 3 {
                ScrollView { rows }.frame(height: 186)
            } else { rows }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var rows: some View {
        VStack(spacing: 6) {
            ForEach(volumes) { volume in
                Button { selected = volume.id } label: {
                    row(volume)
                }.buttonStyle(SidebarItemStyle()).help(volume.mountPath)
                    .popover(isPresented: Binding(get: { selected == volume.id }, set: { if !$0 { selected = nil } })) {
                        StorageDashboardVolumeCard(volume: volume, sourceTitles: titles, isExpanded: true)
                            .frame(width: 360).padding(12)
                    }
            }
        }
    }

    private func row(_ volume: StorageVolumeSnapshot) -> some View {
        let system = volume.mountPath == "/"
        let tint = system ? InstrumentDesign.ColorRole.diskRead : InstrumentDesign.ColorRole.diskWrite
        let fraction = volume.totalCapacity > 0 ? Double(volume.usedBytes) / Double(volume.totalCapacity) : nil
        return HStack(spacing: 11) {
            Image(systemName: system ? "internaldrive.fill" : "externaldrive.fill")
                .font(.system(size: 17)).foregroundStyle(tint).frame(width: 36, height: 36)
                .background(tint.opacity(0.095), in: RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Text(volume.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let fraction { Text(L10n.percent(fraction)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }
                if let fraction {
                    GeometryReader { proxy in
                        Capsule().fill(tint.opacity(0.11)).overlay(alignment: .leading) {
                            Capsule().fill(tint.gradient).frame(width: proxy.size.width * fraction)
                        }
                    }.frame(height: 5).accessibilityHidden(true)
                    HStack(spacing: 3) {
                        Text(L10n.format("当前已用 %@", AgentStorageSizeFormatter.string(volume.usedBytes)))
                        Text(verbatim: "/")
                        Text(AgentStorageSizeFormatter.string(volume.totalCapacity))
                    }.font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.78)
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                } else { Text(L10n.text("缺口")).font(.caption).foregroundStyle(.secondary) }
            }
        }.padding(.horizontal, 4).frame(height: 60).contentShape(Rectangle())
    }
}

private struct StorageMapDashboardData {
    let sources: [StorageMapDashboardSource]
    let sourceTitles: [StorageSourceID: String]

    init(
        items: [StorageMapDashboardItem],
        volumes: [StorageVolumeSnapshot],
        safeCleanupBytesBySource: [StorageSourceID: UInt64]
    ) {
        sourceTitles = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.title) })

        var allocationsBySource: [StorageSourceID: [StorageMapVolumeAllocation]] = [:]
        for volume in volumes {
            for usage in volume.sourceUsages where usage.allocatedBytes > 0 {
                allocationsBySource[usage.sourceID, default: []].append(
                    StorageMapVolumeAllocation(
                        volumeID: volume.id,
                        volumeName: volume.name,
                        allocatedBytes: usage.allocatedBytes
                    )
                )
            }
        }

        sources = items.map { item in
            StorageMapDashboardSource(
                item: item,
                safeCleanupBytes: safeCleanupBytesBySource[item.id] ?? 0,
                volumeAllocations: (allocationsBySource[item.id] ?? []).sorted {
                    if $0.allocatedBytes != $1.allocatedBytes {
                        return $0.allocatedBytes > $1.allocatedBytes
                    }
                    return $0.volumeName.localizedStandardCompare($1.volumeName) == .orderedAscending
                }
            )
        }
    }
}

private struct StorageMapDashboardSource: Identifiable {
    let item: StorageMapDashboardItem
    let safeCleanupBytes: UInt64
    let volumeAllocations: [StorageMapVolumeAllocation]

    var id: StorageSourceID { item.id }
    var title: String { item.title }
    var family: StorageSourceFamily { item.family }
    var bytes: UInt64 { item.displayBytes }
}

/// The dashboard is refreshed while a scan is running. Keep this projection
/// deliberately small so the live view tree does not retain every source's
/// resource tree and other detail-only data.
struct StorageMapDashboardItem: Identifiable {
    let id: StorageSourceID
    let title: String
    let family: StorageSourceFamily
    let symbol: String
    let activity: StorageSourceActivityPresentation
    let displayBytes: UInt64

    init(
        candidate: StorageSourceCandidate,
        activity: StorageSourceActivityPresentation,
        displayBytes: UInt64
    ) {
        id = candidate.id
        title = L10n.text(candidate.descriptor.title)
        family = candidate.descriptor.family
        symbol = candidate.descriptor.symbol
        self.activity = activity
        self.displayBytes = displayBytes
    }
}

private struct StorageMapVolumeAllocation: Identifiable {
    let volumeID: String
    let volumeName: String
    let allocatedBytes: UInt64

    var id: String { volumeID }
}

/// All three header elements exist once. Measure their actual widths before
/// placing them, including both actions and the selected language's title.
private struct StorageMapHeaderLayout: Layout {
    struct Cache {
        var title: CGSize
        var metrics: CGSize
        var actions: CGSize
        var minimumTitleWidth: CGFloat
    }

    func makeCache(subviews: Subviews) -> Cache {
        let titleWidth = ceil((L10n.text("空间地图") as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 22, weight: .semibold)
        ]).width) + 2
        let preferredTitleWidth = max(210, titleWidth)
        return Cache(
            title: subviews[0].sizeThatFits(.init(width: preferredTitleWidth, height: nil)),
            metrics: subviews[1].sizeThatFits(.unspecified),
            actions: subviews[2].sizeThatFits(.unspecified),
            minimumTitleWidth: titleWidth
        )
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = makeCache(subviews: subviews)
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        let width = proposal.width ?? cache.title.width + cache.metrics.width + cache.actions.width + 48
        let frames = frames(width: width, cache: cache)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        for (index, frame) in frames(width: bounds.width, cache: cache).enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func frames(width: CGFloat, cache: Cache) -> [CGRect] {
        let title = cache.title
        let metrics = cache.metrics
        let actions = cache.actions
        if title.width + metrics.width + actions.width + 48 <= width {
            let height = max(title.height, max(metrics.height, actions.height))
            return [
                CGRect(x: 0, y: (height - title.height) / 2, width: title.width, height: title.height),
                CGRect(x: title.width + 24, y: (height - metrics.height) / 2,
                       width: metrics.width, height: metrics.height),
                CGRect(x: width - actions.width, y: (height - actions.height) / 2,
                       width: actions.width, height: actions.height)
            ]
        }
        if cache.minimumTitleWidth + actions.width + 16 <= width {
            let topHeight = max(title.height, actions.height)
            return [
                CGRect(x: 0, y: 0, width: min(title.width, width - actions.width - 16), height: title.height),
                CGRect(x: 0, y: topHeight + 16, width: metrics.width, height: metrics.height),
                CGRect(x: width - actions.width, y: 0, width: actions.width, height: actions.height)
            ]
        }
        return [
            CGRect(x: 0, y: 0, width: width, height: title.height),
            CGRect(x: 0, y: title.height + 16, width: metrics.width, height: metrics.height),
            CGRect(x: 0, y: title.height + metrics.height + 32, width: actions.width, height: actions.height)
        ]
    }
}

private struct StorageMapDashboardHeader: View {
    let analyzedBytes: UInt64?
    let entryCount: Int?
    let volumeCount: Int
    let scannedAt: Date?
    let analysisActivity: StorageMapAnalysisActivity?
    let safeCleanupBytes: UInt64
    let isPresentingLiveResults: Bool
    let isAnalysisRunning: Bool
    let isStopping: Bool
    let canAnalyze: Bool
    let startAnalysis: () -> Void
    let stopAnalysis: () -> Void
    let openSafeCleanup: () -> Void

    var body: some View {
        StorageMapHeaderLayout {
            titleBlock
            summaryMetrics
            actionGroup
        }
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("空间地图"))
                .font(.system(size: 24, weight: .semibold)).accessibilityAddTraits(.isHeader)
                .lineLimit(1)
            HStack(spacing: 6) {
                Circle()
                    .fill(analysisActivity == nil ? Color.secondary.opacity(0.6) : InstrumentDesign.ColorRole.diskWrite)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .modifier(StorageMapTextShimmer(isActive: analysisActivity != nil))
            }
            .frame(height: 16, alignment: .leading)
            .help(activityDescription)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(activityDescription)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summaryMetrics: some View {
        HStack(spacing: 0) {
            StorageMapHeaderMetric(
                value: analyzedBytes.map(AgentStorageSizeFormatter.string) ?? "—",
                label: isPresentingLiveResults ? L10n.text("扫描中占用（待核对）") : L10n.text("已分析空间"),
                width: 148
            )
            metricDivider
            StorageMapHeaderMetric(
                value: entryCount.map { L10n.number($0) } ?? "—",
                label: L10n.text("文件系统条目"),
                width: 126
            )
            .help(L10n.text("按文件身份去重，包含文件、目录和符号链接。"))
            metricDivider
            StorageMapHeaderMetric(
                value: volumeCount > 0 ? L10n.number(volumeCount) : "—",
                label: L10n.text("磁盘卷"),
                width: 60
            )
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var metricDivider: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor).opacity(0.58))
            .frame(width: 1, height: 38)
            .padding(.horizontal, 18)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var actionGroup: some View {
        HStack(spacing: 10) {
            Button(action: isAnalysisRunning ? stopAnalysis : startAnalysis) {
                HStack(spacing: 8) {
                    if isAnalysisRunning {
                        Image(systemName: isStopping ? "ellipsis" : "stop.fill")
                            .font(.system(size: isStopping ? 12 : 9, weight: .medium))
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .frame(width: 22, height: 22)
                    }
                    Text(L10n.text(isStopping ? "正在停止" : (isAnalysisRunning ? "停止分析" : "重新分析")))
                        .lineLimit(1)
                }
                .font(.callout.weight(.medium))
                .contentShape(Rectangle())
            }
            .buttonStyle(StorageMapHeaderActionButtonStyle(kind: isAnalysisRunning ? .analyzing : .standard))
            .help(L10n.text(isStopping ? "正在停止" : (isAnalysisRunning ? "停止分析" : "重新分析空间地图")))
            .accessibilityIdentifier("storage-map-dashboard-reanalyze")
            .disabled(!canAnalyze || isStopping)

            if safeCleanupBytes > 0 {
                Button(action: openSafeCleanup) {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 18, weight: .semibold))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L10n.text("可清理项目占用"))
                                .font(.caption.weight(.medium))
                            Text(AgentStorageSizeFormatter.string(safeCleanupBytes))
                                .font(.system(.callout, design: .rounded, weight: .semibold))
                                .monospacedDigit()
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(StorageMapHeaderActionButtonStyle(kind: .cleanup))
                .help(L10n.text("查看可安全清理的缓存"))
                .accessibilityIdentifier("storage-map-safe-cleanup-scope")
            }
        }
    }

    private var detailText: String {
        if isStopping { return L10n.text("正在停止") }
        if let activity = analysisActivity {
            if let source = activity.rows.first {
                return L10n.format("%@ · %@", source.title, source.phaseTitle)
            }
            return activity.title
        }
        if isAnalysisRunning { return L10n.text("正在分析") }
        if let scannedAt {
            return L10n.format(
                "更新于 %@",
                L10n.date(scannedAt, date: .omitted, time: .shortened)
            )
        }
        return L10n.text("等待你开始只读分析")
    }

    private var activityDescription: String {
        guard let activity = analysisActivity else { return detailText }
        return ([activity.title, activity.summary].compactMap { $0 }
            + activity.rows.map { $0.title + " · " + $0.detail }).joined(separator: "\n")
    }
}

private enum StorageMapHeaderActionButtonKind {
    case standard
    case analyzing
    case cleanup
}

private struct StorageMapHeaderActionButtonStyle: ButtonStyle {
    let kind: StorageMapHeaderActionButtonKind

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        StorageMapHeaderActionButtonBody(
            label: configuration.label,
            kind: kind,
            isEnabled: isEnabled,
            isPressed: configuration.isPressed
        )
    }
}

private struct StorageMapHeaderActionButtonBody<Label: View>: View {
    let label: Label
    let kind: StorageMapHeaderActionButtonKind
    let isEnabled: Bool
    let isPressed: Bool

    @State private var isHovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.instrumentReduceMotion) private var reduceMotion

    var body: some View {
        label
            .frame(width: 166, height: 52)
            .foregroundStyle(foregroundColor)
            .background(backgroundColor, in: buttonShape)
            .background {
                if kind == .analyzing {
                    buttonShape.fill(InstrumentDesign.Palette.canvasRaised)
                }
            }
            .overlay {
                buttonShape.strokeBorder(borderColor, lineWidth: isHovering ? 1 : 0.75)
            }
            .contentShape(buttonShape)
            .opacity(isEnabled ? 1 : 0.46)
            .scaleEffect(isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.1), value: isPressed)
            .animation(.easeOut(duration: 0.14), value: isHovering)
            .onHover { isHovering = $0 }
    }

    private var buttonShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: InstrumentDesign.Radius.panel)
    }

    private var foregroundColor: Color {
        switch kind {
        case .standard: .primary
        case .analyzing: .primary
        case .cleanup: InstrumentDesign.ColorRole.cleanup
        }
    }

    private var backgroundColor: Color {
        switch kind {
        case .standard:
            if isPressed { return Color.primary.opacity(0.14) }
            if isHovering { return Color.primary.opacity(0.11) }
            return Color(nsColor: .controlBackgroundColor).opacity(0.92)
        case .analyzing:
            return Color.primary.opacity(isPressed ? 0.1 : (isHovering ? 0.065 : 0.025))
        case .cleanup:
            if isPressed { return InstrumentDesign.ColorRole.cleanup.opacity(0.24) }
            if isHovering { return InstrumentDesign.ColorRole.cleanup.opacity(0.2) }
            return InstrumentDesign.ColorRole.cleanup.opacity(0.14)
        }
    }

    private var borderColor: Color {
        switch kind {
        case .standard:
            return isHovering
                ? Color.primary.opacity(0.3)
                : Color(nsColor: .separatorColor).opacity(0.9)
        case .analyzing:
            return Color.primary.opacity(isHovering ? 0.28 : (colorScheme == .dark ? 0.18 : 0.14))
        case .cleanup:
            return InstrumentDesign.ColorRole.cleanup.opacity(isHovering ? 0.58 : 0.32)
        }
    }
}

private struct StorageMapHeaderMetric: View {
    let value: String
    let label: String
    let width: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            StorageMapNumberText(value, size: 20, weight: .semibold, rounded: true)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        .help(label)
        .accessibilityElement(children: .combine)
    }
}

private struct StorageSourceScopeControl: View {
    @Binding var scope: StorageMapScope

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width >= 640 {
                GlassSegmentedControl("来源分类", selection: $scope) {
                    scopeOptions
                }
            } else {
                Picker(L10n.text("来源分类"), selection: $scope) {
                    scopeOptions
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: 720)
        .frame(height: 32)
    }

    private var scopeOptions: some View {
        ForEach(StorageMapScope.allCases) { item in
            Text(item.title)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .tag(item)
        }
    }
}

private struct StorageDashboardVolumeCard: View {
    let volume: StorageVolumeSnapshot
    let sourceTitles: [StorageSourceID: String]
    var minimumHeight: CGFloat = 190
    var fillsAvailableHeight = false
    var isExpanded = false

    var body: some View {
        cardSurface
            .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var cardSurface: some View {
        if fillsAvailableHeight {
            GeometryReader { proxy in
                cardContent
                    .padding(16)
                    .frame(
                        width: proxy.size.width,
                        height: proxy.size.height,
                        alignment: .topLeading
                    )
                    .glassSurface(padding: 0)
            }
        } else {
            cardContent
                .padding(16)
                .frame(
                    minWidth: 0,
                    maxWidth: .infinity,
                    minHeight: minimumHeight,
                    alignment: .topLeading
                )
                .glassSurface(padding: 0)
        }
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 13) {
            volumeHeader

            if isExpanded {
                Spacer(minLength: 0)
            }

            volumeSummary(diameter: isExpanded ? 112 : 84)

            if isExpanded {
                Spacer(minLength: 0)
            }

            StorageDashboardCapacityBar(
                volume: volume,
                sourceTitles: sourceTitles
            )
        }
    }

    private var volumeHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: volume.mountPath == "/" ? "internaldrive.fill" : "externaldrive.fill")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(volume.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(volume.mountPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func volumeSummary(diameter: CGFloat) -> some View {
        HStack(spacing: isExpanded ? 24 : 18) {
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.17), lineWidth: isExpanded ? 15 : 13)
                Circle()
                    .trim(from: 0, to: usedShare)
                    .stroke(
                        InstrumentDesign.ColorRole.read,
                        style: StrokeStyle(
                            lineWidth: isExpanded ? 15 : 13,
                            lineCap: .butt
                        )
                    )
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    Text(L10n.percent(Double(usedShare)))
                        .font(.caption.weight(.semibold).monospacedDigit())
                    Text(L10n.text("已用"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: diameter, height: diameter)
            .accessibilityElement(children: .combine)

            VStack(alignment: .leading, spacing: isExpanded ? 12 : 8) {
                volumeFact(
                    title: L10n.text("已用"),
                    value: AgentStorageSizeFormatter.string(volume.usedBytes)
                )
                Divider()
                volumeFact(
                    title: L10n.text("可用空间"),
                    value: AgentStorageSizeFormatter.string(volume.availableCapacity)
                )
                .help(L10n.text("系统报告的当前可用空间；共享块、快照和可清除空间会影响实际释放量。"))
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var usedShare: CGFloat {
        guard volume.totalCapacity > 0 else { return 0 }
        return min(1, max(0, CGFloat(Double(volume.usedBytes) / Double(volume.totalCapacity))))
    }

    private func volumeFact(title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(.caption, design: .rounded, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct StorageDashboardCapacityBar: View {
    let volume: StorageVolumeSnapshot
    let sourceTitles: [StorageSourceID: String]

    var body: some View {
        GeometryReader { proxy in
            let currentSegments = segments
            let spacing: CGFloat = 3
            let widths = segmentWidths(
                availableWidth: proxy.size.width,
                segments: currentSegments,
                spacing: spacing
            )

            HStack(spacing: spacing) {
                ForEach(Array(currentSegments.enumerated()), id: \.element.id) { index, segment in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(segment.color)
                        .frame(width: widths[index])
                        .help(L10n.format(
                            "%@ · %@",
                            segment.title,
                            AgentStorageSizeFormatter.string(segment.bytes)
                        ))
                }
            }
            .frame(
                width: proxy.size.width,
                height: proxy.size.height,
                alignment: .leading
            )
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .frame(height: 15)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("磁盘空间使用构成"))
        .accessibilityValue(L10n.percent(Double(usedShare)))
    }

    private var segments: [StorageDashboardCapacitySegment] {
        let total = max(1, volume.totalCapacity)
        let allocationScale = volume.analyzedBytes > volume.usedBytes && volume.analyzedBytes > 0
            ? Double(volume.usedBytes) / Double(volume.analyzedBytes) : 1
        var values = volume.sourceUsages.map { usage in
            StorageDashboardCapacitySegment(
                id: usage.sourceID.rawValue,
                title: sourceTitles[usage.sourceID] ?? usage.sourceID.rawValue,
                bytes: usage.allocatedBytes,
                share: CGFloat(Double(usage.allocatedBytes) * allocationScale / Double(total)),
                color: storageDashboardSourceColor(usage.sourceID)
            )
        }
        if volume.otherBytes > 0 {
            values.append(StorageDashboardCapacitySegment(
                id: "other",
                title: L10n.text("其它"),
                bytes: volume.otherBytes,
                share: CGFloat(Double(volume.otherBytes) / Double(total)),
                color: Color.secondary.opacity(0.48)
            ))
        }
        if volume.availableCapacity > 0 {
            values.append(StorageDashboardCapacitySegment(
                id: "available",
                title: L10n.text("可用空间"),
                bytes: volume.availableCapacity,
                share: CGFloat(Double(volume.availableCapacity) / Double(total)),
                color: Color.secondary.opacity(0.16)
            ))
        }
        return values.filter { $0.share > 0 }
    }

    private var usedShare: CGFloat {
        guard volume.totalCapacity > 0 else { return 0 }
        return min(1, max(0, CGFloat(Double(volume.usedBytes) / Double(volume.totalCapacity))))
    }

    private func segmentWidths(
        availableWidth: CGFloat,
        segments: [StorageDashboardCapacitySegment],
        spacing: CGFloat
    ) -> [CGFloat] {
        guard !segments.isEmpty else { return [] }

        let totalSpacing = spacing * CGFloat(max(0, segments.count - 1))
        let contentWidth = max(0, availableWidth - totalSpacing)
        let shareTotal = max(0.000_001, segments.reduce(0) { $0 + $1.share })
        return segments.map { contentWidth * ($0.share / shareTotal) }
    }
}

private struct StorageDashboardCapacitySegment: Identifiable {
    let id: String
    let title: String
    let bytes: UInt64
    let share: CGFloat
    let color: Color
}

/// Header and rows share one column contract and one breakpoint. Longer
/// translations expand the relevant column before the table chooses its mode.
private struct StorageSourceTableColumns {
    let identity = Self.width("来源", minimum: 220)
    let family = Self.width("来源分类", minimum: 130)
    let size = Self.width("已分析空间", minimum: 105)
    let volumes = Self.width("磁盘卷", minimum: 230)
    let cleanup = Self.width("可安全清理", minimum: 110)
    let status = Self.width("状态", minimum: 105)

    var requiredWidth: CGFloat {
        identity + family + size + volumes + cleanup + status
            + 5 * 16 + 10 + 34 + 2 * 14
    }

    private static func width(_ key: String, minimum: CGFloat) -> CGFloat {
        max(minimum, ceil((L10n.text(key) as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 11)
        ]).width) + 4)
    }
}

// Revealing a row can also reset two filters. Resolve the row in its actual
// enclosing document after AppKit has laid out the newly visible sources.
private struct StorageSourceReveal: NSViewRepresentable {
    let request: Int
    @Environment(\.instrumentReduceMotion) private var reduced
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ anchor: Anchor, context: Context) {
        guard anchor.request != request else { return }
        anchor.request = request
        DispatchQueue.main.async { [weak anchor] in
            guard let anchor, anchor.request == request, anchor.window != nil,
                  let scroller = anchor.enclosingScrollView, let document = scroller.documentView else { return }
            document.layoutSubtreeIfNeeded()
            let row = anchor.convert(anchor.bounds, to: document)
            let clip = scroller.contentView
            let visible = clip.documentVisibleRect
            guard !visible.contains(row.insetBy(dx: 2, dy: 0)) else { return }
            let target = NSRect(x: visible.minX, y: row.midY - visible.height / 2,
                                width: visible.width, height: visible.height)
            let origin = clip.constrainBoundsRect(target).origin
            if reduced { clip.scroll(to: origin) }
            else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    clip.animator().setBoundsOrigin(origin)
                }
            }
            scroller.reflectScrolledClipView(clip)
        }
    }
    final class Anchor: NSView { var request: Int? }
}

private struct StorageSourceTable: View {
    let availableWidth: CGFloat
    let sources: [StorageMapDashboardSource]
    let focused: StorageSourceID?
    let revealRequest: Int
    let openAvailability: (StorageSourceID) -> StorageSourceResultAccess
    let unavailableMessage: (StorageSourceID, StorageSourceResultAccess) -> String
    let canReanalyze: (StorageSourceID) -> Bool
    let openSource: (StorageSourceID) -> String?
    let reanalyze: (StorageSourceID) -> Void

    var body: some View {
        let columns = StorageSourceTableColumns()
        let usesWideLayout = availableWidth >= columns.requiredWidth

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.text("来源"))
                    .font(.callout.weight(.semibold))
                Spacer(minLength: 8)
                Text(L10n.format("%d 个来源", sources.count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                StorageSourceTableHeader(columns: columns, usesWideLayout: usesWideLayout)
                Divider()
                if sources.isEmpty {
                    ContentUnavailableView {
                        Label(
                            L10n.text("此分类暂无来源"),
                            systemImage: "line.3.horizontal.decrease.circle"
                        )
                    } description: {
                        Text(L10n.text("切换到其他来源分类查看已发现的应用与工具。"))
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                } else {
                    VStack(spacing: 0) {
                        ForEach(sources) { source in
                            VStack(spacing: 0) {
                                if source.id != sources.first?.id { Divider().opacity(0.45).padding(.leading, 32) }
                                let access = openAvailability(source.id)
                                StorageSourceTableRow(
                                    columns: columns,
                                    usesWideLayout: usesWideLayout,
                                    source: source,
                                    openAvailability: access,
                                    unavailableMessage: unavailableMessage(source.id, access),
                                    canReanalyze: canReanalyze(source.id),
                                    openSource: openSource,
                                    reanalyze: reanalyze
                                )
                                .background(focused == source.id ? Color.blue.opacity(0.10) : .clear)
                                .accessibilityAddTraits(focused == source.id ? .isSelected : [])
                                if focused == source.id {
                                    HStack {
                                        Text(source.title).fontWeight(.medium)
                                        Spacer()
                                        Text(L10n.text("可清理"))
                                        Text(AgentStorageSizeFormatter.string(source.safeCleanupBytes)).monospacedDigit()
                                    }.padding(.horizontal, 18).frame(height: 34).background(Color.blue.opacity(0.06))
                                }
                            }.id(source.id)
                            .background {
                                if focused == source.id { StorageSourceReveal(request: revealRequest) }
                            }
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12)).instrumentSurface()
        }
    }
}

private struct StorageSourceTableHeader: View {
    let columns: StorageSourceTableColumns
    let usesWideLayout: Bool

    var body: some View {
        Group {
            if usesWideLayout {
                wideContent
            } else {
                compactContent
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(InstrumentDesign.ColorRole.diskRead.opacity(0.052))
        .accessibilityHidden(true)
    }

    private var wideContent: some View {
        HStack(spacing: 10) {
            HStack(spacing: 16) {
                header(L10n.text("来源"), width: columns.identity)
                header(L10n.text("来源分类"), width: columns.family)
                header(L10n.text("已分析空间"), width: columns.size, alignment: .trailing)
                header(L10n.text("磁盘卷"), width: columns.volumes)
                header(L10n.text("可安全清理"), width: columns.cleanup, alignment: .trailing)
                header(L10n.text("状态"), width: columns.status, alignment: .trailing)
            }
            Color.clear.frame(width: 34)
        }
    }

    private var compactContent: some View {
        HStack(spacing: 10) {
            HStack(spacing: 12) {
                Text(L10n.text("来源"))
                    .lineLimit(1)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                header(L10n.text("已分析空间"), width: max(112, columns.size), alignment: .trailing)
                header(L10n.text("状态"), width: max(96, columns.status), alignment: .trailing)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: 34)
        }
    }

    private func header(
        _ title: String,
        width: CGFloat,
        alignment: Alignment = .leading
    ) -> some View {
        Text(title)
            .lineLimit(1)
            .frame(width: width, alignment: alignment)
    }
}

private struct StorageSourceTableRow: View {
    let columns: StorageSourceTableColumns
    let usesWideLayout: Bool
    let source: StorageMapDashboardSource
    let openAvailability: StorageSourceResultAccess
    let unavailableMessage: String
    let canReanalyze: Bool
    let openSource: (StorageSourceID) -> String?
    let reanalyze: (StorageSourceID) -> Void

    @State private var isHovering = false
    @State private var isOpening = false
    @State private var accessFeedback: String?
    @State private var openTask: Task<Void, Never>?
    @State private var feedbackTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 10) {
            Button(action: requestOpen) {
                Group {
                    if usesWideLayout {
                        wideContent
                    } else {
                        compactContent
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(openAvailability.canPresent
                ? L10n.text("查看专属分析")
                : unavailableMessage)

            reanalysisControl
                .frame(width: 34, height: 30)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, usesWideLayout ? 0 : 6)
        .frame(minHeight: 56)
        .background(isHovering ? Color.primary.opacity(0.045) : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onChange(of: openAvailability) { _, access in
            if access.canPresent {
                feedbackTask?.cancel()
                accessFeedback = nil
            }
        }
        .onDisappear {
            openTask?.cancel()
            feedbackTask?.cancel()
        }
    }

    private var wideContent: some View {
        HStack(spacing: 16) {
            identity.frame(width: columns.identity, alignment: .leading)
            family.frame(width: columns.family, alignment: .leading)
            size.frame(width: columns.size, alignment: .trailing)
            volumeDistribution.frame(width: columns.volumes, alignment: .leading)
            safeCleanup.frame(width: columns.cleanup, alignment: .trailing)
            status.frame(width: columns.status, alignment: .trailing)
        }
    }

    private var compactContent: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                identity
                HStack(spacing: 8) {
                    family
                    volumeDistribution
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            size.frame(width: max(112, columns.size), alignment: .trailing)
            status.frame(width: max(96, columns.status), alignment: .trailing)
        }
    }

    private var identity: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(storageDashboardSourceColor(source.id))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            StorageSourceBrandIcon(
                sourceID: source.id,
                fallbackSymbol: source.item.symbol
            )
            Text(source.title)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            if isOpening {
                ProgressView().controlSize(.mini)
            }
        }
    }

    private var family: some View {
        Text(source.family.title)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var size: some View {
        StorageMapNumberText(
            AgentStorageSizeFormatter.string(source.bytes),
            size: 13,
            weight: .medium,
            rounded: true
        )
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var volumeDistribution: some View {
        if let accessFeedback {
            Label(accessFeedback, systemImage: "exclamationmark.circle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
                .lineLimit(1)
                .truncationMode(.tail)
        } else if source.volumeAllocations.count == 1,
                  let allocation = source.volumeAllocations.first {
            Text(L10n.format(
                "%@ · %@",
                allocation.volumeName,
                AgentStorageSizeFormatter.string(allocation.allocatedBytes)
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        } else if source.volumeAllocations.count > 1 {
            Text(L10n.format("%d 块磁盘", source.volumeAllocations.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            Text("—")
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var safeCleanup: some View {
        if source.safeCleanupBytes > 0 {
            Text(AgentStorageSizeFormatter.string(source.safeCleanupBytes))
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(InstrumentDesign.ColorRole.cleanup)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            Text("—").foregroundStyle(.tertiary)
        }
    }

    private var status: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(statusTitle)
                .font(.caption)
                .foregroundStyle(statusColor)
                .lineLimit(1)
        }
        .padding(.horizontal, 7).frame(height: 22).background(statusColor.opacity(0.075), in: Capsule())
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var reanalysisControl: some View {
        switch StorageSourceReanalysisControlState.resolve(
            activityState: source.item.activity.state,
            canReanalyze: canReanalyze
        ) {
        case .available:
            Button {
                reanalyze(source.id)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(AppIconButtonStyle(size: 28))
            .help(L10n.text("重新分析"))
            .accessibilityLabel(L10n.text("重新分析"))
        case .analyzing:
            ProgressView()
                .controlSize(.mini)
                .allowsHitTesting(false)
        case .hidden:
            Color.clear.allowsHitTesting(false)
        }
    }

    private var statusTitle: String {
        switch source.item.activity.state {
        case .ready, .queued: L10n.text("等待分析")
        case .active: L10n.text("正在更新")
        case .complete: L10n.text("结果完整")
        case .partial: L10n.text("部分结果")
        }
    }

    private var statusColor: Color {
        switch source.item.activity.state {
        case .ready, .queued: .secondary
        case .active: .primary.opacity(0.72)
        case .complete: InstrumentDesign.ColorRole.healthy
        case .partial: .orange
        }
    }

    private func requestOpen() {
        guard !isOpening else { return }
        isOpening = true
        accessFeedback = nil
        openTask?.cancel()
        openTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            let feedback = openSource(source.id)
            isOpening = false
            if let feedback { presentFeedback(feedback) }
        }
    }

    private func presentFeedback(_ message: String) {
        accessFeedback = message
        feedbackTask?.cancel()
        feedbackTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            accessFeedback = nil
        }
    }
}

private func storageDashboardSourceColor(_ id: StorageSourceID) -> Color {
    switch id {
    case .chrome: .cyan
    case .go, .gradle, .androidSDK, .flutter, .homebrew: Color(red: 0.15, green: 0.58, blue: 0.46)
    case .npm: .orange
    case .pnpm, .pip, .toolCaches: .teal
    case .bun: .yellow
    case .cocoaPods, .claude: Color(red: 0.32, green: 0.56, blue: 0.68)
    case .rust: Color(red: 0.68, green: 0.34, blue: 0.24)
    case .xcode, .cursor: .indigo
    case .vscode: .blue
    case .simulators: Color(red: 0.52, green: 0.45, blue: 0.71)
    case .docker: .orange
    case .podman: Color(red: 0.62, green: 0.43, blue: 0.24)
    case .workspace: .gray
    case .codex, .openCode: Color(red: 0.28, green: 0.45, blue: 0.72)
    default: .secondary
    }
}
