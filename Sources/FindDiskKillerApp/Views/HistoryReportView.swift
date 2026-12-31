import FindDiskKillerCore
import SwiftUI

struct HistoryEmptyState: View {
    let title: String
    let message: String
    let openDataSettings: () -> Void
    @Environment(\.instrumentReduceMotion) private var reduced
    @State private var showingIllustration = false

    var body: some View {
        VStack(spacing: 0) {
            InstrumentArtwork("history", width: 174, height: 126)
                .shadow(color: .black.opacity(0.10), radius: 3, y: 3)
                .offset(y: showingIllustration || reduced ? 0 : 6)
                .animation(reduced ? nil : .smooth(duration: 0.32), value: showingIllustration)
                .onAppear { showingIllustration = true }
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 21, weight: .semibold)).foregroundStyle(InstrumentInk.strong)
                .accessibilityAddTraits(.isHeader).padding(.top, 18)
            Text(message)
                .font(.system(size: 13)).lineSpacing(4).foregroundStyle(InstrumentInk.secondary)
                .frame(maxWidth: 356).padding(.top, 8)
            Button(action: openDataSettings) {
                HStack(spacing: 6) {
                    Text(L10n.text("打开数据设置"))
                    Image(systemName: "arrow.right").font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(AppActionButtonStyle(kind: .primary))
            .accessibilityIdentifier("history-data-settings").padding(.top, 22)
        }
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, InstrumentDesign.Spacing.page)
        .padding(.bottom, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct HistoryReportView: View {
    let history: HistoryModel
    let openDataSettings: () -> Void
    @State private var range: HistoryRetention = .sevenDays
    @State private var trendMetric: HistoryTrendMetric = .disk
    @State private var reloadID = 0
    @State private var exportError: String?

    init(history: HistoryModel, openDataSettings: @escaping () -> Void = {}) {
        self.history = history
        self.openDataSettings = openDataSettings
    }

    var body: some View {
        VStack(spacing: 0) {
            reportToolbar
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .focusedSceneValue(\.historyRefreshAction, { reloadID &+= 1 })
        .task(id: ReportRequest(range: range, reload: reloadID)) {
            await history.loadReport(range: range)
        }
        .alert(L10n.text("无法导出历史分析"), isPresented: exportErrorBinding) {
            Button(L10n.text("好"), role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
    }

    private struct ReportRequest: Equatable {
        let range: HistoryRetention
        let reload: Int
    }

    private var reportToolbar: some View {
        InstrumentPageHeader("历史分析") {
            HStack(spacing: InstrumentDesign.Spacing.related) {
                Text(L10n.text("分析周期"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                PageSegments(title: "分析周期", selection: $range, values: HistoryRetention.allCases) { $0.localizedTitle }
                    .frame(minWidth: 176, idealWidth: 260, maxWidth: 260)

                reportStatus
                    .frame(width: 156, height: 30, alignment: .leading)
                    .lineLimit(1)

                if case .loaded(let report) = history.reportState {
                    Menu {
                        Button {
                            export(report, as: .pdf)
                        } label: {
                            Label(L10n.text("导出 PDF"), systemImage: "doc.richtext")
                        }
                        Button {
                            export(report, as: .csv)
                        } label: {
                            Label(L10n.text("导出 CSV"), systemImage: "tablecells")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .menuStyle(.borderlessButton)
                    .help(L10n.text("导出历史分析"))
                    .accessibilityLabel(L10n.text("导出历史分析"))
                    .frame(width: 30)
                } else {
                    Color.clear.frame(width: 30, height: 30).accessibilityHidden(true)
                }

                Button {
                    reloadID &+= 1
                } label: {
                    InstrumentGlyph.refresh.icon(17, weight: 1.9)
                }
                .buttonStyle(AppIconButtonStyle(size: 30))
                .disabled(history.requestedRange != nil || history.isClearing)

                .help(L10n.text("刷新分析"))
                .accessibilityLabel(L10n.text("刷新分析"))
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch history.reportState {
        case .idle, .loading:
            loadingView
        case .failed(let message):
            ContentUnavailableView {
                Label(L10n.text("无法读取历史分析"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(L10n.text("重试")) {
                    reloadID &+= 1
                }
                .buttonStyle(AppActionButtonStyle(kind: .primary))
            }
        case .loaded(let report):
            if report.trend.isEmpty {
                emptyView
            } else {
                reportContent(report)
            }
        }
    }

    private var loadingView: some View {
        HistoryReportLoadingContent(range: range)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("正在加载历史分析"))
    }

    private var emptyView: some View {
        HistoryEmptyState(
            title: history.configuration.isEnabled ? L10n.text("正在积累历史数据") : L10n.text("尚未保存监测历史"),
            message: history.configuration.isEnabled
                ? L10n.text("完成第一个分钟汇总后，这里会出现趋势和应用排名。")
                : L10n.text("开启后可查看趋势和应用排名。每分钟汇总一次，仅保存在这台 Mac 上。"),
            openDataSettings: openDataSettings)
    }

    private func reportContent(_ report: HistoryReport) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: InstrumentDesign.Spacing.section) {
                reportHeader(report)
                    .glassSurface(padding: 18)

                metricBand(report)
                    .glassSurface(padding: 18)

                trendSection(report)
                    .glassSurface(padding: 18)

                insightSection(report)
                    .glassSurface(padding: 18)

                applicationSection(report)
                    .glassSurface(padding: 18)
            }
            .padding([.horizontal, .bottom], InstrumentDesign.Spacing.page)
        }
        .background(InstrumentDesign.Palette.canvas)
    }

    private func reportHeader(_ report: HistoryReport) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 5) {
                Text(report.range.localizedAnalysisTitle)
                    .font(.title2.weight(.semibold))
                Text(L10n.date(report.start, date: .abbreviated, time: .omitted)
                    + " – "
                    + L10n.date(report.end, date: .abbreviated, time: .omitted))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            coverageStatus(report.summary.coverage)
        }
    }

    private func metricBand(_ report: HistoryReport) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                writeMetric(report)
                metricDivider
                readMetric(report)
                metricDivider
                cpuMetric(report)
                metricDivider
                networkMetric(report)
            }
            .frame(minWidth: 680)

            Grid(horizontalSpacing: 32, verticalSpacing: 20) {
                GridRow {
                    writeMetric(report)
                    readMetric(report)
                }
                GridRow {
                    cpuMetric(report)
                    networkMetric(report)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func writeMetric(_ report: HistoryReport) -> some View {
        ReportMetric(
            title: L10n.text("物理写入"),
            value: report.summary.diskObservedSeconds > 0
                ? ByteRateFormatter.bytes(report.summary.diskWriteBytes)
                : L10n.text("不可用"),
            glyph: .write,
            color: InstrumentDesign.ColorRole.diskWrite
        )
    }

    private func readMetric(_ report: HistoryReport) -> some View {
        ReportMetric(
            title: L10n.text("物理读取"),
            value: report.summary.diskObservedSeconds > 0
                ? ByteRateFormatter.bytes(report.summary.diskReadBytes)
                : L10n.text("不可用"),
            glyph: .read,
            color: InstrumentDesign.ColorRole.diskRead
        )
    }

    private func cpuMetric(_ report: HistoryReport) -> some View {
        ReportMetric(
            title: L10n.text("平均 CPU"),
            value: report.summary.averageCPUPercent.map(PercentFormatter.cpu) ?? L10n.text("不可用"),
            glyph: .chip,
            color: InstrumentDesign.ColorRole.cpu
        )
    }

    private func networkMetric(_ report: HistoryReport) -> some View {
        ReportMetric(
            title: L10n.text("网络传输"),
            value: report.summary.networkObservedSeconds > 0
                ? ByteRateFormatter.bytes(
                    report.summary.networkReceiveBytes + report.summary.networkSendBytes
                )
                : L10n.text("不可用"),
            glyph: .transfer,
            color: InstrumentDesign.ColorRole.read
        )
    }

    private var metricDivider: some View {
        Divider().frame(height: 48).padding(.horizontal, 20)
    }

    private func trendSection(_ report: HistoryReport) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(trendMetric.chartTitle)
                    .font(.headline)
                Spacer()
                GlassSegmentedControl(
                    "趋势指标",
                    selection: $trendMetric
                ) {
                    ForEach(HistoryTrendMetric.allCases) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .frame(width: 210)
            }

            CommittedHistoryTrend(report: report, metric: trendMetric,
                                  revision: history.reportRevision, coverage: metricCoverage(report.summary))
                .equatable()
            .id(report.range)
        }
    }

    private func insightSection(_ report: HistoryReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("周期观察"))
                .font(.headline)
            InstrumentGlyph.scope.label(insightText(report))
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func applicationSection(_ report: HistoryReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.text("主要应用"))
                    .font(.headline)
            }

            if report.applications.isEmpty {
                Text(history.configuration.savesApplicationActivity
                    ? L10n.text("这个周期还没有应用级活动。")
                    : L10n.text("当前仅保存整机与设备聚合。"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                HistoryApplicationTable(applications: report.applications, revision: history.reportRevision)
            }
        }
    }

    @ViewBuilder
    private var reportStatus: some View {
        if case .loaded(let report) = history.reportState,
           history.requestedRange != nil || history.refreshFailure != nil || report.range != range {
            let displayed = L10n.format("当前显示和导出：%@", report.range.localizedTitle)
            let shortTitle = L10n.format("正在显示 %@", report.range.localizedTitle)
            if history.requestedRange != nil {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    ViewThatFits(in: .horizontal) {
                        Text(displayed).fixedSize()
                        Text(shortTitle)
                    }.font(.caption).accessibilityLabel(displayed)
                }.help(displayed + "\n" + storageStatusText)
            } else {
                StatusNotice(messages: [history.refreshFailure, displayed, storageStatusText].compactMap { $0 },
                             summary: shortTitle,
                             action: .init(title: L10n.text("重试")) { reloadID &+= 1 })
            }
        } else {
            ViewThatFits(in: .horizontal) {
                storageStatus.fixedSize()
                Image(systemName: storageStatusSymbol).foregroundStyle(storageStatusColor)
                    .accessibilityLabel(storageStatusText)
            }.help(storageStatusText)
        }
    }

    private var storageStatus: some View {
        Label(storageStatusText, systemImage: storageStatusSymbol)
            .font(.caption)
            .foregroundStyle(storageStatusColor)
    }

    private var storageStatusText: String {
        guard history.configuration.isEnabled else {
            return L10n.text("历史保存已关闭")
        }
        return switch history.storageInfo.state {
        case .normal: L10n.text("历史保存正常")
        case .nearingLimit: L10n.text("接近空间上限")
        case .optimizing: L10n.text("正在优化历史")
        case .compacted: L10n.text("部分明细已精简")
        case .paused: L10n.text("已暂停历史保存")
        case .unavailable: L10n.text("历史数据库不可用")
        }
    }

    private var storageStatusSymbol: String {
        guard history.configuration.isEnabled else { return "pause.circle" }
        return switch history.storageInfo.state {
        case .normal: "checkmark.circle"
        case .nearingLimit: "externaldrive.badge.exclamationmark"
        case .optimizing: "arrow.triangle.2.circlepath"
        case .compacted: "rectangle.compress.vertical"
        case .paused, .unavailable: "exclamationmark.triangle"
        }
    }

    private var storageStatusColor: Color {
        guard history.configuration.isEnabled else { return .secondary }
        return switch history.storageInfo.state {
        case .normal: .secondary
        case .optimizing: .blue
        case .compacted, .nearingLimit: .orange
        case .paused, .unavailable: .red
        }
    }

    private func insightText(_ report: HistoryReport) -> String {
        guard report.summary.diskCoverage >= 0.7 else {
            return L10n.text("当前周期数据覆盖不足 70%，暂不生成与上一周期的比较结论。")
        }
        guard let previous = report.previousPeriodDiskWriteBytes, previous > 0 else {
            return L10n.text("上一周期数据不足；当前结论仅基于已覆盖时间，不会用零值补齐缺口。")
        }
        let change = (Double(report.summary.diskWriteBytes) / Double(previous) - 1) * 100
        if abs(change) < 5 {
            return L10n.text("物理写入与上一周期基本持平。")
        }
        return change > 0
            ? L10n.format("物理写入较上一周期增加 %.0f%%。", change)
            : L10n.format("物理写入较上一周期减少 %.0f%%。", abs(change))
    }

    private func metricCoverage(_ summary: HistorySummary) -> Double {
        switch trendMetric {
        case .disk: summary.diskCoverage
        case .cpu: summary.cpuCoverage
        case .network: summary.networkCoverage
        }
    }

    private func coverageStatus(_ coverage: Double) -> some View {
        let clampedCoverage = min(max(coverage, 0), 1)
        return VStack(alignment: .trailing, spacing: 5) {
            Label(
                L10n.format("数据覆盖 %@", L10n.coverage(clampedCoverage)),
                systemImage: coverage >= 0.8 ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
            )
            .font(.callout.weight(.medium))
            .foregroundStyle(coverage >= 0.8 ? Color.green : Color.orange)
            ProgressView(value: clampedCoverage)
                .progressViewStyle(.linear)
                .tint(coverage >= 0.8 ? .green : .orange)
                .frame(width: 132)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("数据覆盖"))
        .accessibilityValue(L10n.coverage(clampedCoverage))
    }

    private func export(_ report: HistoryReport, as format: HistoryExportFormat) {
        Task {
            do {
                try await HistoryReportExporter.presentSavePanel(for: report, format: format)
            } catch {
                exportError = L10n.errorDescription(error)
            }
        }
    }

    private var exportErrorBinding: Binding<Bool> {
        Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )
    }
}

struct HistoryReportNavigationPlaceholder: View {
    var body: some View {
        VStack(spacing: 0) {
            HistoryReportLoadingToolbar()
            HistoryReportLoadingContent()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct HistoryReportLoadingToolbar: View {
    var body: some View {
        InstrumentPageHeader("历史分析") {
            HStack(spacing: InstrumentDesign.Spacing.related) {
                Text(L10n.text("分析周期"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                PageSegments(title: "分析周期", selection: .constant(.sevenDays), values: HistoryRetention.allCases) { $0.localizedTitle }
                    .frame(minWidth: 176, idealWidth: 260, maxWidth: 260)
                RoundedRectangle(cornerRadius: 4)
                    .fill(.quaternary).frame(width: 106, height: 12)
                    .frame(width: 156, height: 30, alignment: .leading)
                Color.clear.frame(width: 30, height: 30)
                InstrumentGlyph.refresh.icon(17, weight: 1.9)
                    .frame(width: 30, height: 30)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct HistoryReportLoadingContent: View {
    var range: HistoryRetention = .sevenDays
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: InstrumentDesign.Spacing.section) {
                header
                    .glassSurface(padding: 18)

                metricBand
                    .glassSurface(padding: 18)

                trendSection
                    .glassSurface(padding: 18)

                insightSection
                    .glassSurface(padding: 18)

                applicationSection
                    .glassSurface(padding: 18)
            }
            .padding([.horizontal, .bottom], InstrumentDesign.Spacing.page)
        }
        .redacted(reason: .placeholder)
        .background(InstrumentDesign.Palette.canvas)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 5) {
                Text(range.localizedAnalysisTitle).font(.title2.weight(.semibold))
                RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 164, height: 15)
            }
            Spacer()
            RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 132, height: 26)
        }.accessibilityHidden(true)
    }

    private var metricBand: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                metric(L10n.text("物理写入"))
                metricDivider
                metric(L10n.text("物理读取"))
                metricDivider
                metric(L10n.text("平均 CPU"))
                metricDivider
                metric(L10n.text("网络传输"))
            }
            .frame(minWidth: 680)

            Grid(horizontalSpacing: 32, verticalSpacing: 20) {
                GridRow {
                    metric(L10n.text("物理写入"))
                    metric(L10n.text("物理读取"))
                }
                GridRow {
                    metric(L10n.text("平均 CPU"))
                    metric(L10n.text("网络传输"))
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func metric(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.caption)
            RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 88, height: 20)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metricDivider: some View {
        Divider().frame(height: 48).padding(.horizontal, 20)
    }

    private var trendSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.text("磁盘活动趋势"))
                    .font(.headline)
                Spacer()
                GlassSegmentedControl(
                    "趋势指标",
                    selection: Binding.constant(HistoryTrendMetric.disk)
                ) {
                    ForEach(HistoryTrendMetric.allCases) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .frame(width: 210)
            }

            VStack(spacing: 10) {
                chartPlaceholder
                timelinePlaceholder
            }
        }
    }

    private var chartPlaceholder: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                ForEach(0..<5, id: \.self) { _ in
                    Divider()
                    Spacer()
                }
            }

            HStack(spacing: 14) {
                Label(L10n.text("写入"), systemImage: "circle.fill")
                Label(L10n.text("读取"), systemImage: "circle.fill")
            }
            .font(.caption)
            .padding(.leading, 72)
            .padding(.top, 4)
        }
        .frame(height: 270)
    }

    private var timelinePlaceholder: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 5)
                .fill(.quaternary)
                .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22)
            RoundedRectangle(cornerRadius: 6)
                .fill(.quaternary)
                .frame(width: 120, height: 26)
        }
        .padding(.leading, 72)
        .padding(.trailing, 8)
        .frame(height: 30)
        .padding(.top, 7)
    }

    private var insightSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("周期观察"))
                .font(.headline)
            Label(
                L10n.text("当前周期数据覆盖不足 70%，暂不生成与上一周期的比较结论。"),
                systemImage: "scope"
            )
            .foregroundStyle(.secondary)
        }
    }

    private var applicationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("主要应用"))
                .font(.headline)
            HistoryApplicationTable(applications: [], isLoading: true)
        }
    }
}

private struct ReportMetric: View {
    let title: String
    let value: String
    let glyph: InstrumentGlyph
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            glyph.label(title, size: 15)
                .font(.caption)
                .foregroundStyle(color)
            Text(value)
                .font(.title2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// Keep refresh indicators and export state out of the chart preparation path.
private struct CommittedHistoryTrend: View, Equatable {
    let report: HistoryReport
    let metric: HistoryTrendMetric
    let revision: Int
    let coverage: Double
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.metric == rhs.metric && lhs.report.range == rhs.report.range
    }
    var body: some View {
        HistoryTrendChart(points: report.trend, metric: metric, coverage: coverage, reportDomain: report.start...report.end)
    }
}
