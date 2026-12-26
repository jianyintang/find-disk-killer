import AppKit
import FindDiskKillerCore
import SwiftUI

struct StorageMapDashboardView: View {
    @Binding var scope: StorageMapScope
    let model: StorageMapModel
    let agentStorage: AgentStorageModel
    @State private var panel: StorageInspectorTab?
    private var workspace: SpaceWorkspace { model.explorer.workspace }
    private var selectedVolume: String? {
        get { workspace.location.volume }
        nonmutating set { workspace.location.volume = newValue }
    }
    private var period: StoragePeriod {
        get { workspace.page.period }
        nonmutating set { workspace.page.period = newValue }
    }
    private var order: StorageSourceOrder {
        get { workspace.page.sourceOrder }
        nonmutating set { workspace.page.sourceOrder = newValue }
    }
    private var growingOnly: Bool {
        get { workspace.page.growingOnly }
        nonmutating set { workspace.page.growingOnly = newValue }
    }
    private var problemsOnly: Bool {
        get { workspace.page.problemsOnly }
        nonmutating set { workspace.page.problemsOnly = newValue }
    }
    private var cleanupOnly: Bool {
        get { workspace.page.cleanupOnly }
        nonmutating set { workspace.page.cleanupOnly = newValue }
    }
    @State private var focusedSource: StorageSourceID?
    @State private var revealRequest = 0

    let items: [StorageMapDashboardItem]
    let volumes: [StorageVolumeSnapshot]
    let scannedAt: Date?
    let analysisActivity: StorageMapAnalysisActivity?
    let safeCleanupBytes: UInt64?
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
    let cleanup: StorageSafeCleanupIndex

    private var dashboardData: StorageMapDashboardData {
        StorageMapDashboardData(
            items: items,
            volumes: volumes,
            selectedVolume: selectedVolume,
            safeCleanupBytesBySource: selectedVolume.map { cleanup.bytesByVolume[$0] ?? [:] } ?? safeCleanupBytesBySource,
            change: { id in
                guard selectedVolume == nil, model.trends.batch == model.snapshot?.id, model.snapshot?.result(for: id)?.isComplete == true else { return nil }
                return model.trends.delta(id, period: period)
            }
        )
    }

    var body: some View {
        // Build the volume/source projection once per dashboard update. This
        // projection used to be recomputed once for every child of the hero
        // and table, including its sorting and localized title map.
        let data = dashboardData

        GeometryReader { proxy in
            let contentWidth = max(0, proxy.size.width - 2 * InstrumentPageHeaderLayout.horizontalPadding)
            dashboardContent(data: data, availableWidth: contentWidth)
                .padding(.horizontal, InstrumentPageHeaderLayout.horizontalPadding)
                .padding(.top, InstrumentPageHeaderLayout.topPadding)
                .padding(.bottom, 12)
                .scrollIndicators(.automatic)
                .onChange(of: workspace.location.scope) { _, next in scope = next; focusedSource = nil }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .background(InstrumentCanvas())
        .tint(InstrumentInk.accent)
        .sheet(item: $panel) { tab in
            StorageInspector(model: model, agents: agentStorage, tab: tab, period: Binding(get: { period }, set: { period = $0 }))
        }
        .onChange(of: volumes.map(\.id)) { _, ids in
            if let selectedVolume, !ids.contains(selectedVolume) { self.selectedVolume = nil }
        }
    }

    private func dashboardContent(
        data: StorageMapDashboardData,
        availableWidth: CGFloat
    ) -> some View {
        let scoped = data.sources.filter { workspace.location.scope.includes($0.family) }
        let visible = scoped.filter { source in
            (!cleanupOnly || source.safeCleanupBytes > 0)
                && (!growingOnly || (source.change ?? 0) > 0)
                && (!problemsOnly || model.snapshot?.result(for: source.id)?.isComplete != true || model.refreshErrorsBySource[source.id] != nil)
                && (selectedVolume == nil || source.volumeAllocations.contains { $0.volumeID == selectedVolume })
        }
        let filtered = order == .defaultOrder ? visible : visible.sorted { lhs, rhs in
            switch order {
            case .defaultOrder: false
            case .size: lhs.bytes > rhs.bytes
            case .growth: (lhs.change ?? .min) > (rhs.change ?? .min)
            case .cleanup: lhs.safeCleanupBytes > rhs.safeCleanupBytes
            case .date: (model.trends.history[lhs.id.rawValue]?.last?.date ?? .distantPast) > (model.trends.history[rhs.id.rawValue]?.last?.date ?? .distantPast)
            }
        }
        let explorer = model.explorer
        return VStack(alignment: .leading, spacing: 8) {
            StorageScanHeader(
                model: model,
                volumeCount: volumes.count,
                scannedAt: scannedAt,
                analysisActivity: analysisActivity,
                safeCleanupBytes: safeCleanupBytes.map { _ in scoped.reduce(UInt64(0)) { $0 + $1.safeCleanupBytes } },
                isAnalysisRunning: isAnalysisRunning || explorer.running,
                isStopping: isStopping,
                canAnalyze: canAnalyze && !workspace.executing,
                startAnalysis: startAnalysis,
                stopAnalysis: stopAnalysis,
                openSafeCleanup: {
                    workspace.location.perspective = .cleanup
                    workspace.page.query = ""
                }
            )

            StorageMapStatusBar(
                checked: items.lazy.filter { model.snapshot?.result(for: $0.id)?.isComplete == true }.count,
                total: items.count,
                notices: StorageMapNotices(
                    error: errorMessage,
                    showingPrevious: model.needsValidation || ((model.isWorking || !model.reanalyzingSourceIDs.isEmpty) && model.snapshot != nil),
                    requiresValidation: model.needsValidation,
                    skipped: skippedEntryCount + explorer.failures,
                    unmapped: model.snapshot?.unmappedBytes ?? 0,
                    shared: conflictBytes
                ),
                availableWidth: availableWidth,
                panel: $panel,
                scan: isAnalysisRunning ? model.progress : nil
            )

            StorageExplorerView(model: model, volumes: volumes, width: availableWidth,
                                sources: data.sources.compactMap { source in
                return SpaceSourceSummary(id: source.id, name: source.title, symbol: source.item.symbol,
                                          bytes: source.bytes,
                                          detail: ([source.family.title] + source.volumeAllocations.map(\.volumeName)).joined(separator: "  ·  "),
                                          family: source.family)
            }, cleanup: cleanup, openSource: openSource) {
                ScrollView {
                    sourceList(availableWidth: availableWidth, filtered: filtered)
                }
            }
        }.environment(\.storageAgentTasks, agentStorage)
    }

    private func sourceList(availableWidth: CGFloat, filtered: [StorageMapDashboardSource]) -> some View {
        @Bindable var workspace = workspace
        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                SpaceViewChoices(selection: $workspace.location.perspective, width: availableWidth)
                Spacer(minLength: 0)
                Menu {
                    Picker(L10n.text("排序"), selection: Binding(get: { order }, set: { order = $0 })) {
                        ForEach(StorageSourceOrder.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker(L10n.text("对比"), selection: Binding(get: { period }, set: { period = $0 })) {
                        ForEach(StoragePeriod.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle(L10n.text("仅显示增长"), isOn: Binding(get: { growingOnly }, set: { growingOnly = $0 }))
                    Toggle(L10n.text("需要核对"), isOn: Binding(get: { problemsOnly }, set: { problemsOnly = $0 }))
                    Button(L10n.text("重置")) {
                        selectedVolume = nil
                        problemsOnly = false
                        growingOnly = false
                        cleanupOnly = false
                        order = .defaultOrder
                        period = .last
                        workspace.location.scope = .all
                    }
                } label: {
                    InstrumentGlyph.refine.menuIcon
                }.menuStyle(.borderlessButton).fixedSize()
                    .overlay(alignment: .topLeading) {
                        if selectedVolume != nil || growingOnly || problemsOnly || order != .defaultOrder {
                            Circle().fill(InstrumentInk.accent).frame(width: 5, height: 5)
                                .offset(x: -3, y: 1).allowsHitTesting(false)
                        }
                    }
                    .help(L10n.text("筛选与排序")).accessibilityLabel(L10n.text("筛选与排序"))
                Toggle(L10n.text("有可清理项"), isOn: Binding(get: { cleanupOnly }, set: {
                    cleanupOnly = $0
                    focusedSource = nil
                })).toggleStyle(.checkbox).fixedSize()
            }.padding(.horizontal, 14).frame(height: 44)
            StorageSourceTable(
                availableWidth: availableWidth,
                sources: filtered.filter { workspace.page.query.isEmpty || $0.title.localizedStandardContains(workspace.page.query) },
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

private struct StorageMapDashboardData {
    let sources: [StorageMapDashboardSource]
    let sourceTitles: [StorageSourceID: String]

    init(
        items: [StorageMapDashboardItem],
        volumes: [StorageVolumeSnapshot],
        selectedVolume: String?,
        safeCleanupBytesBySource: [StorageSourceID: UInt64],
        change: (StorageSourceID) -> Int64?
    ) {
        sourceTitles = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.title) })

        var allocationsBySource: [StorageSourceID: [StorageMapVolumeAllocation]] = [:]
        for volume in volumes where selectedVolume == nil || selectedVolume == volume.id {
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
                selectedVolume: selectedVolume,
                change: change(item.id),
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
    let selectedVolume: String?
    let change: Int64?
    let safeCleanupBytes: UInt64
    let volumeAllocations: [StorageMapVolumeAllocation]

    var id: StorageSourceID { item.id }
    var title: String { item.title }
    var family: StorageSourceFamily { item.family }
    var bytes: UInt64 { selectedVolume == nil ? item.displayBytes : volumeAllocations.first?.allocatedBytes ?? 0 }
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
    let hasMeasurement: Bool
    let displayBytes: UInt64

    init(
        candidate: StorageSourceCandidate,
        activity: StorageSourceActivityPresentation,
        displayBytes: UInt64?
    ) {
        id = candidate.id
        title = L10n.text(candidate.descriptor.title)
        family = candidate.descriptor.family
        symbol = candidate.descriptor.symbol
        self.activity = activity
        hasMeasurement = displayBytes != nil
        self.displayBytes = displayBytes ?? 0
    }
}

private struct StorageMapVolumeAllocation: Identifiable {
    let volumeID: String
    let volumeName: String
    let allocatedBytes: UInt64

    var id: String { volumeID }
}

/// The list stays on its last usable snapshot during refresh. Only the meter
/// consumes the partial counters. The two generations must never be added.
struct StorageScanReading: Equatable {
    let bytes: UInt64?
    let entries: Int?

    static func resolve(scan: StorageScanProgress?, baseline: Self, supplemental: Self) -> Self {
        if let scan {
            let started = scan.processedEntryCount > 0 || scan.processedBytes > 0
                || scan.completedSourceCount > 0 || scan.phase == .reconciling || scan.phase == .finished
            return Self(bytes: started ? scan.processedBytes : nil, entries: started ? scan.processedEntryCount : nil)
        }
        return Self(bytes: baseline.bytes.map { $0 + (supplemental.bytes ?? 0) },
                    entries: baseline.entries.map { $0 + (supplemental.entries ?? 0) })
    }
}

private struct StorageScanHeader: View {
    let model: StorageMapModel
    let volumeCount: Int
    let scannedAt: Date?
    let analysisActivity: StorageMapAnalysisActivity?
    let safeCleanupBytes: UInt64?
    let isAnalysisRunning: Bool
    let isStopping: Bool
    let canAnalyze: Bool
    let startAnalysis: () -> Void
    let stopAnalysis: () -> Void
    let openSafeCleanup: () -> Void

    private var reading: StorageScanReading {
        let explorer = model.explorer
        let scan = model.phase == .scanning || isStopping ? model.progress : nil
        let supplemental: StorageScanReading
        if scan != nil || explorer.batch != model.snapshot?.id && !explorer.running {
            supplemental = .init(bytes: nil, entries: nil)
        } else if explorer.running {
            supplemental = .init(bytes: explorer.meter.bytes, entries: explorer.meter.entries)
        } else {
            supplemental = .init(bytes: explorer.reports.reduce(0) { $0 + $1.bytes },
                                 entries: explorer.reports.reduce(0) { $0 + $1.count })
        }
        return .resolve(scan: scan,
                        baseline: .init(bytes: model.snapshot?.totalAllocatedBytes, entries: model.snapshot?.measuredEntryCount),
                        supplemental: supplemental)
    }

    var body: some View {
        let counters = reading
        let detecting = model.phase == .detecting
        let activity = detecting
            ? StorageMapAnalysisActivity(title: L10n.text("正在定位数据位置"), summary: nil, rows: [], isStopping: false)
            : (model.explorer.running ? model.explorer.activity : analysisActivity ?? model.explorer.activity)
        StorageMapDashboardHeader(
            analyzedBytes: counters.bytes, entryCount: counters.entries, volumeCount: volumeCount,
            scannedAt: scannedAt, analysisActivity: activity, safeCleanupBytes: safeCleanupBytes,
            isPresentingLiveResults: isAnalysisRunning, isAnalysisRunning: isAnalysisRunning,
            isStopping: isStopping, canAnalyze: canAnalyze, startAnalysis: startAnalysis,
            stopAnalysis: stopAnalysis, openSafeCleanup: openSafeCleanup,
            detecting: detecting, interrupted: model.explorer.interrupted || model.scanInterrupted
        )
    }
}

struct StorageMapNotices {
    let messages: [String]
    let summary: String
    let warning: Bool

    init(error: String?, showingPrevious: Bool, requiresValidation: Bool, skipped: Int, unmapped: UInt64, shared: UInt64) {
        var details: [String] = []
        if let error { details.append(error) }
        if showingPrevious { details.append(L10n.text("当前显示上次核对结果")) }
        if skipped > 0 { details.append(L10n.text("部分位置无法读取，容量可能偏低")) }
        if unmapped > 0 { details.append(L10n.format("未定位磁盘卷 %@", AgentStorageSizeFormatter.string(unmapped))) }
        if shared > 0 {
            details.append(L10n.format("%@ 共享占用无法唯一归属，已在总量中计入一次。", AgentStorageSizeFormatter.string(shared)))
        }
        messages = details
        warning = error != nil || skipped > 0 || requiresValidation
        if error != nil || (!showingPrevious && skipped > 0) {
            summary = L10n.text("需要核对")
        } else if details.count == 1 && shared > 0 {
            summary = L10n.format("共享占用 %@", AgentStorageSizeFormatter.string(shared))
        } else {
            summary = details.first ?? ""
        }
    }
}

struct StorageMapStatusBar: View {
    @Environment(\.storageAgentTasks) private var tasks
    let checked: Int
    let total: Int
    let notices: StorageMapNotices
    let availableWidth: CGFloat
    @Binding var panel: StorageInspectorTab?
    var scan: StorageScanProgress? = nil

    var body: some View {
        HStack(spacing: 10) {
            if StorageReadScope.isReadOnly {
                InstrumentGlyph.shield.label(L10n.text("只读验收"), size: 14).foregroundStyle(InstrumentInk.secondary).fixedSize()
            }
            Group {
                if let tasks, !tasks.runningProviders.isEmpty {
                    MapAgentControls(tasks: tasks)
                } else if let scan, scan.totalSourceCount > 0 {
                    let count = min(scan.completedSourceCount, scan.totalSourceCount)
                    countLabel("来源进度 %@ / %@", count, scan.totalSourceCount, icon: "circle.dotted")
                        .foregroundStyle(InstrumentInk.secondary)
                } else {
                    countLabel("已核对 %@ / %@ 个来源", checked, total, icon: "checkmark.circle")
                        .foregroundStyle(InstrumentInk.secondary)
                }
            }.lineLimit(1).layoutPriority(1).frame(width: availableWidth >= 860 ? 196 : 130, alignment: .leading)
            StatusNotice(messages: notices.messages,
                         summary: notices.summary, showsCount: true,
                         symbol: notices.warning ? "exclamationmark.triangle.fill" : "info.circle.fill",
                         tint: notices.warning ? InstrumentInk.caution : InstrumentInk.secondary)
                .frame(minWidth: 32, maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("storage-map-notices")
            ForEach(StorageInspectorTab.allCases) { tab in
                Button { panel = tab } label: {
                    HStack(spacing: 5) {
                        tab.glyph.illustration(19)
                        if availableWidth >= 1040 || (tab == .scope && availableWidth >= 720) {
                            Text(tab.title).lineLimit(1)
                        }
                    }.padding(.horizontal, 6).frame(height: 24).contentShape(Rectangle())
                }.buttonStyle(SidebarItemStyle(selected: panel == tab, indicator: false))
                    .fixedSize().accessibilityIdentifier("storage-inspector-" + tab.rawValue)
                    .accessibilityLabel(tab.title).help(tab.title)
            }
        }
        .controlSize(.small).font(.caption).frame(height: 26)
    }

    private func countLabel(_ key: String, _ count: Int, _ total: Int, icon: String) -> some View {
        let a = L10n.number(count), b = L10n.number(total)
        let description = L10n.format(key, a, b)
        return ViewThatFits(in: .horizontal) {
            Label(description, systemImage: icon).fixedSize()
            Label(a + " / " + b, systemImage: icon).fixedSize()
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore).accessibilityLabel(description)
        .help(description + "\n" + L10n.text("统计已识别来源的文件分配空间，不代表整个磁盘的已用空间。"))
    }
}

struct StorageMapDashboardHeader: View {
    let analyzedBytes: UInt64?
    let entryCount: Int?
    let volumeCount: Int
    let scannedAt: Date?
    let analysisActivity: StorageMapAnalysisActivity?
    let safeCleanupBytes: UInt64?
    let isPresentingLiveResults: Bool
    let isAnalysisRunning: Bool
    let isStopping: Bool
    let canAnalyze: Bool
    let startAnalysis: () -> Void
    let stopAnalysis: () -> Void
    let openSafeCleanup: () -> Void
    var detecting = false
    var interrupted = false

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                InstrumentPageTitle("空间地图").minimumScaleFactor(0.78).layoutPriority(2)
                DeletedFileButton()
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    actions(compact: false).fixedSize()
                    actions(compact: true).fixedSize()
                }.layoutPriority(1)
            }.frame(height: InstrumentPageHeaderLayout.minimumHeight)
            GeometryReader { proxy in
                let width = proxy.size.width
                let compact = width < 735
                let pad: CGFloat = compact ? 14 : 22
                let available = max(4, width - 2 * pad - (compact ? 0 : 62))
                let metrics = min(available * (compact ? 0.62 : 0.65), 690)
                HStack(spacing: 0) {
                    if !compact { ScanArtwork(active: live && analysisActivity?.rows.first?.directory != true).padding(.trailing, 6) }
                    StorageMapHeaderMetric(
                        value: analyzedBytes.map(AgentStorageSizeFormatter.string) ?? "—",
                        label: L10n.text(isPresentingLiveResults ? "本轮已测" : "已分析空间"),
                        width: metrics * (compact ? 0.52 : 0.41), compact: compact,
                        primary: true
                    )
                    metricDivider
                    StorageMapHeaderMetric(
                        value: entryCount.map { L10n.number($0) } ?? "—",
                        label: L10n.text(isPresentingLiveResults ? "已检查条目" : "文件系统条目"),
                        width: metrics * (compact ? 0.48 : 0.39), compact: compact
                    ).help(L10n.text("按文件身份去重，包含文件、目录和符号链接。"))
                    if !compact {
                        metricDivider
                        StorageMapHeaderMetric(value: volumeCount > 0 ? L10n.number(volumeCount) : "—",
                                               label: L10n.text("磁盘卷"), width: metrics * 0.2, compact: false)
                    }
                    Spacer(minLength: 0)
                    activityBlock(compact: compact)
                        .frame(width: max(0, min(compact ? 166 : 206, available - metrics - 4)), alignment: .leading)
                }
                .padding(.horizontal, pad)
                .frame(width: width, height: 80)
                .instrumentSurface(elevated: true, radius: 16)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }.frame(height: 80)
        }
    }

    @Environment(\.instrumentReduceMotion) private var reduced
    private var live: Bool { (isAnalysisRunning || detecting) && !isStopping }

    private func activityBlock(compact: Bool) -> some View {
        let source = live ? analysisActivity?.rows.first : nil
        return HStack(spacing: 10) {
            if !compact || source != nil {
                Group {
                    if let id = source?.sourceID {
                        StorageSourceBrandIcon(sourceID: id, fallbackSymbol: "shippingbox", size: 27)
                    } else if let provider = source?.provider {
                        ToolBrandIcon(brand: .provider(provider), size: 27)
                    } else if source?.directory == true {
                        ReadingFolder()
                    } else if live {
                        InstrumentGlyph.scope.illustration(26)
                    } else {
                        InstrumentGlyph.clock.illustration(23)
                    }
                }
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(source?.title ?? detailText)
                    .font(.system(size: compact ? 12 : 14, weight: .semibold))
                    .truncationMode(.middle).foregroundStyle(InstrumentInk.strong)
                if let source, source.title != source.phaseTitle {
                    Text(source.phaseTitle).font(.caption).foregroundStyle(InstrumentInk.secondary)
                } else if compact && volumeCount > 0 {
                    Text(L10n.text("磁盘卷") + "  " + L10n.number(volumeCount))
                        .font(.caption).foregroundStyle(InstrumentInk.secondary)
                }
            }.lineLimit(1).minimumScaleFactor(0.84)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentTransition(reduced ? .identity : .opacity)
                .animation(reduced ? nil : .easeInOut(duration: 0.16), value: source?.id)
        }
        .help(activityDescription).accessibilityElement(children: .ignore)
        .accessibilityLabel(activityDescription).accessibilityIdentifier("map-current-activity")
    }

    private var metricDivider: some View {
        Rectangle().fill(InstrumentInk.separator).frame(width: 1, height: 38).accessibilityHidden(true)
    }

    private var actionTitle: String {
        if isStopping { return "正在停止" }
        if isAnalysisRunning { return "停止分析" }
        return detecting ? "正在检测" : "重新分析"
    }

    @ViewBuilder
    private func actions(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Button(action: isAnalysisRunning ? stopAnalysis : startAnalysis) {
                HStack(spacing: 8) {
                    if detecting && !isAnalysisRunning {
                        InstrumentGlyph.search.icon(17)
                    } else if isAnalysisRunning {
                        if isStopping { Image(systemName: "ellipsis").frame(width: 18) }
                        else { InstrumentArtwork("stop", width: 22, height: 22) }
                    } else {
                        InstrumentGlyph.refresh.icon(17, weight: 1.9)
                    }
                    Text(L10n.text(actionTitle))
                        .lineLimit(1).minimumScaleFactor(0.76)
                }
                .font(.callout.weight(.semibold))
                .contentShape(Rectangle())
            }
            .buttonStyle(StorageMapHeaderActionButtonStyle(kind: isAnalysisRunning ? .analyzing : .standard, width: compact ? 121 : 154))
            .help(L10n.text(isAnalysisRunning || detecting || isStopping ? actionTitle : "重新分析空间地图"))
            .accessibilityIdentifier("storage-map-dashboard-reanalyze")
            .disabled(!canAnalyze || isStopping || (detecting && !isAnalysisRunning))

            Button(action: openSafeCleanup) {
                HStack(spacing: 8) {
                    if !compact { InstrumentGlyph.cleanup.illustration(26) }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.text("可清理项目占用"))
                            .font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.76)
                        Text(safeCleanupBytes.map(AgentStorageSizeFormatter.string) ?? "—")
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                            .monospacedDigit()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(StorageMapHeaderActionButtonStyle(kind: .cleanup, width: compact ? 118 : 156))
            .help(L10n.text("查看可安全清理的缓存"))
            .accessibilityIdentifier("storage-map-safe-cleanup-scope")
            .disabled((safeCleanupBytes ?? 0) == 0)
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
        if interrupted { return L10n.text("分析已停止") }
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
    let width: CGFloat

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        StorageMapHeaderActionButtonBody(
            label: configuration.label,
            kind: kind, width: width,
            isEnabled: isEnabled,
            isPressed: configuration.isPressed
        )
    }
}

private struct StorageMapHeaderActionButtonBody<Label: View>: View {
    let label: Label
    let kind: StorageMapHeaderActionButtonKind
    let width: CGFloat
    let isEnabled: Bool
    let isPressed: Bool

    @State private var isHovering = false
    @Environment(\.instrumentReduceMotion) private var reduceMotion
    private var prominent: Bool { isEnabled && kind == .cleanup }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        label
            .padding(.horizontal, 8).frame(width: width, height: 42)
            .foregroundStyle(prominent ? InstrumentInk.onPrimary : isEnabled ? InstrumentInk.strong : InstrumentInk.secondary)
            .background {
                shape.fill(prominent ? InstrumentInk.primaryButton : InstrumentInk.surface)
            }
            .overlay {
                shape.fill(InstrumentInk.strong.opacity(isPressed ? 0.1 : isHovering && isEnabled ? 0.05 : 0))
                shape.strokeBorder(prominent ? Color.clear : InstrumentInk.separator, lineWidth: 1)
            }
            .contentShape(shape)
            .scaleEffect(isPressed && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : InstrumentDesign.Motion.feedback, value: isPressed)
            .animation(reduceMotion ? nil : InstrumentDesign.Motion.feedback, value: isHovering)
            .onHover { isHovering = $0 }
    }
}

private struct StorageMapHeaderMetric: View {
    let value: String
    let label: String
    let width: CGFloat
    let compact: Bool
    var primary = false
    @Environment(\.instrumentReduceMotion) private var reduced

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: compact ? 11 : 12, weight: .medium))
                .foregroundStyle(InstrumentInk.secondary).lineLimit(1).minimumScaleFactor(0.8)
            let parts = primary ? value.split(separator: " ", maxSplits: 1) : [value[...]]
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(String(parts.first ?? "—"))
                    .font(.system(size: compact ? 21 : primary ? 30 : 23, weight: .semibold))
                    .tracking(-0.55)
                    .monospacedDigit().foregroundStyle(InstrumentInk.strong)
                if parts.count > 1 {
                    Text(String(parts[1])).font(.system(size: compact ? 11 : 14, weight: .medium))
                        .foregroundStyle(InstrumentInk.secondary)
                }
            }.frame(height: compact ? 26 : 34, alignment: .center)
                .lineLimit(1).minimumScaleFactor(0.7)
                .contentTransition(reduced ? .identity : .numericText())
                .animation(reduced ? nil : .easeOut(duration: 0.12), value: value)
        }
        .padding(.leading, primary ? 0 : (compact ? 12 : 20)).padding(.trailing, 8)
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .ignore).accessibilityLabel(label + "  " + value)
    }
}

struct StorageSourceScopeControl: View {
    @Binding var scope: StorageMapScope

    var body: some View {
        GeometryReader { proxy in
            let widths = Self.segmentWidths[L10n.effectiveLanguage] ?? [:]
            if proxy.size.width >= widths.values.reduce(6, +) {
                PageSegments(title: "来源分类", selection: $scope, values: StorageMapScope.allCases,
                             minimumWidths: widths) { $0.title }
            } else {
                Picker(L10n.text("来源分类"), selection: $scope) {
                    scopeOptions
                }
                .pickerStyle(.menu).labelsHidden().accessibilityLabel(L10n.text("来源分类"))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: 720)
        .frame(height: 32)
    }

    // Give long translations room without forcing every short label to the same width.
    private static let segmentWidths: [AppLanguage: [StorageMapScope: CGFloat]] = {
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        return Dictionary(uniqueKeysWithValues: AppLanguage.allCases.filter { $0 != .system }.map { language in
            let widths = Dictionary(uniqueKeysWithValues: StorageMapScope.allCases.map { scope in
                let label = L10n.text(scope.titleKey, language: language)
                let width = (label as NSString).size(withAttributes: [.font: font]).width
                return (scope, max(48, ceil(width * 0.93) + 18))
            })
            return (language, widths)
        })
    }()

    private var scopeOptions: some View {
        ForEach(StorageMapScope.allCases) { item in
            Text(item == .all ? L10n.text("全部分类") : item.title)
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

            if volume.capacityUnknown == true {
                Text(L10n.text("暂无容量数据")).foregroundStyle(.secondary)
            } else {
                volumeSummary(diameter: isExpanded ? 112 : 84)
            }

            if isExpanded {
                Spacer(minLength: 0)
            }

            if volume.capacityUnknown != true {
                StorageDashboardCapacityBar(volume: volume, sourceTitles: sourceTitles)
            }
        }
    }

    private var volumeHeader: some View {
        HStack(spacing: 10) {
            (volume.mountPath == "/" ? InstrumentGlyph.drive : .portable).icon(21)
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
        if let bytes = volume.conflictBytes, bytes > 0 {
            values.append(StorageDashboardCapacitySegment(id: "conflict", title: L10n.text("未归属"), bytes: bytes,
                share: CGFloat(Double(bytes) * allocationScale / Double(total)), color: .orange))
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
    @Environment(\.storageAgentTasks) private var tasks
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
        VStack(alignment: .trailing, spacing: 2) {
            StorageMapNumberText(source.item.hasMeasurement ? AgentStorageSizeFormatter.string(source.bytes) : L10n.text("—"),
                                 size: 13, weight: .medium, rounded: true)
            if let change = source.change, change != 0 { StorageChangeLabel(bytes: change) }
        }.fixedSize(horizontal: true, vertical: false)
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
        AgentTaskStatus(source: source.id) { sourceStatus }
    }

    private var sourceStatus: some View {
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
        if let tasks, let provider = source.id.agentStorageProvider, tasks.isRunningDetail(provider) {
            if !tasks.isScanning { AgentTaskPauseButton(model: tasks, provider: provider) }
        } else { sourceControl }
    }

    @ViewBuilder
    private var sourceControl: some View {
        switch StorageSourceReanalysisControlState.resolve(
            activityState: source.item.activity.state,
            canReanalyze: canReanalyze
        ) {
        case .available:
            Button {
                reanalyze(source.id)
            } label: {
                InstrumentGlyph.refresh.icon(16)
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

func storageDashboardSourceColor(_ id: StorageSourceID) -> Color {
    StorageSourceCatalog.descriptor(for: id)?.family.color ?? InstrumentInk.mutedMeter
}
