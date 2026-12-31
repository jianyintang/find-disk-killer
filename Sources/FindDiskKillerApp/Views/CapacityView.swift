import FindDiskKillerCore
import SwiftUI

extension CapacityRange {
    var title: String {
        switch self {
        case .day: L10n.text("24 小时")
        case .week: L10n.text("7 天")
        case .month: L10n.text("30 天")
        case .year: L10n.text("1 年")
        }
    }
}

@MainActor @Observable
final class CapacitySession {
    var range = CapacityRange.day { didSet { if oldValue != range { resetFilter() } } }
    var poolID: String? { didSet { if oldValue != poolID { resetFilter() } } }
    var metric = CapacityMetric.utilization
    var selection: ClosedRange<Int>?
    var refresh = 0
    var plot: CapacityPlot?
    var failed = false
    var loading = false

    private func resetFilter() {
        selection = nil
        failed = false
    }

    func clear() {
        plot = nil
        poolID = nil
        selection = nil
        failed = false
    }
}

extension CapacityPool {
    var glyph: InstrumentGlyph { startup ? .drive : .portable }
}

struct CapacityView: View {
    let history: HistoryModel
    let collecting: Bool
    let openMap: (() -> Void)?
    let openSettings: (() -> Void)?
    @Bindable var session: CapacitySession
    @Environment(\.isCachedPageActive) private var active
    @Environment(\.instrumentReduceMotion) private var reduced
    @FocusState private var chartFocused: Bool
    @Namespace private var metricGroup
    @State private var preview: ClosedRange<Int>?
    @State private var showProgress = false

    private struct Request: Equatable {
        let id: String?
        let range: CapacityRange
        let revision: Int
        let clear: Int
        let config: HistoryConfiguration
        let collecting: Bool
        let active: Bool
    }

    private var request: Request {
        Request(id: session.poolID, range: session.range, revision: session.refresh,
                clear: history.clearRevision, config: history.configuration, collecting: collecting,
                active: active && !history.isClearing && session.selection == nil)
    }

    var body: some View {
        let key = request
        let plot = history.isClearing ? nil : session.plot
        let changing = plot.map { $0.report.range != session.range ||
            (session.poolID != nil && $0.report.selected?.id != session.poolID) } ?? false
        let display = changing && session.failed ? nil : plot
        GeometryReader { geometry in
            // A legacy scroller can appear while loading interval details. Keep
            // the time under the pointer fixed across both scroll states.
            let style = NSScroller.preferredScrollerStyle
            let gutter = style == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: style) : 0
            let width = geometry.size.width - gutter - 2 * InstrumentDesign.Spacing.page
            let compact = width < 702
            ScrollView {
                if display?.report.pools.isEmpty == true, !session.failed, let openSettings {
                    HistoryEmptyState(
                        title: !history.configuration.isEnabled ? L10n.text("尚未保存监测历史")
                            : recording ? L10n.text("正在收集磁盘样本") : status,
                        message: history.configuration.isEnabled ? L10n.text("每 5 分钟记录一次容量。空白处没有记录。")
                            : L10n.text("启用后，每 5 分钟在本机记录磁盘名称、总容量和可用空间。"),
                        openDataSettings: openSettings)
                        .frame(minHeight: geometry.size.height)
                } else {
                    content(display, width: width, compact: compact, changing: changing)
                        .frame(maxWidth: max(0, geometry.size.width - gutter))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .task(id: session.loading) {
            showProgress = false
            guard session.loading else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            showProgress = true
        }
        .task(id: key) {
            session.loading = false
            guard key.active else { return }
            repeat {
                session.loading = true
                do {
                    guard let database = history.database else { throw CocoaError(.fileReadUnknown) }
                    let id = key.id ?? session.plot?.report.selected?.id
                    let report = try await database.capacityReport(poolID: id, range: key.range)
                    let plot = try await CapacityPlot(report: report)
                    try Task.checkCancellation()
                    guard request == key else { return }
                    preview = nil
                    session.plot = plot
                    if key.id != nil && key.id != report.selected?.id { session.poolID = nil }
                    session.failed = false
                    await history.refreshStorage()
                } catch {
                    guard !Task.isCancelled, request == key else { return }
                    session.failed = true
                }
                guard !Task.isCancelled, request == key else { return }
                session.loading = false
                do { try await Task.sleep(for: .seconds(session.plot?.report.rows.isEmpty == false ? 60 : 15)) }
                catch { return }
            } while !Task.isCancelled && key.config.isEnabled && key.collecting
        }
    }

    private func content(_ display: CapacityPlot?, width: CGFloat, compact: Bool, changing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 14) {
                toolbar(width: width)
                if let display, !display.report.rows.isEmpty {
                    overview(display, changing: changing, compact: compact)
                } else if display != nil || session.failed {
                    empty(hasPool: display?.report.selected != nil)
                } else {
                    placeholder(compact: compact)
                }
            }.glassSurface(padding: 16)
            if let display, display.report.sampleCount > 1 {
                details(display.report, width: width).disabled(changing)
            } else if display == nil && !session.failed {
                details(nil, width: width).disabled(true).accessibilityHidden(true)
            }
            footer
        }.padding([.horizontal, .bottom], InstrumentDesign.Spacing.page)
    }

    private func toolbar(width: CGFloat) -> some View {
        let pools = session.plot?.report.pools ?? []
        let chosen = pools.first { $0.id == session.poolID } ?? session.plot?.report.selected
        let row = session.plot.flatMap { plot in
            chosen?.id == plot.report.selected?.id ? session.selection.map { plot.report.rows[$0.upperBound] } ?? plot.report.rows.last : nil
        }
        return HStack(spacing: 10) {
            Menu {
                Picker(L10n.text("选择卷"), selection: Binding(
                    get: { chosen?.id }, set: { session.poolID = $0 }
                )) {
                    ForEach(pools) { item in
                        Label { Text(title(item, pools)) } icon: { item.glyph.menuIcon }
                            .tag(Optional(item.id))
                    }
                }.pickerStyle(.inline).labelsHidden()
            } label: {
                HStack(spacing: width < 600 ? 6 : 10) {
                    (chosen?.glyph ?? .drive).illustration(width < 600 ? 30 : 38)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(chosen.map { title($0, pools) } ?? L10n.text("选择卷")).truncationMode(.middle)
                            if !pools.isEmpty {
                                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                                    .foregroundStyle(InstrumentInk.secondary).accessibilityHidden(true)
                            }
                        }.font(.system(size: width < 600 ? 14 : 16, weight: .semibold))
                        if let row {
                            let scope = chosen?.scope == .container ? L10n.text("APFS 共享空间") : L10n.text("容量")
                            let total = ByteRateFormatter.bytes(row.total.magnitude)
                            let description = scope + " · " + total
                            ViewThatFits(in: .horizontal) {
                                Text(description).fixedSize()
                                Text(L10n.text("容量") + " · " + total).fixedSize()
                                Text(total)
                            }.font(.caption).foregroundStyle(InstrumentInk.secondary)
                                .accessibilityLabel(description).help(description)
                        }
                    }.lineLimit(1)
                }.contentShape(Rectangle())
            }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(SegmentPressStyle()).disabled(pools.isEmpty)
                .help(chosen.map { title($0, pools) } ?? L10n.text("选择卷"))
            Spacer(minLength: 0)
            PageSegments(title: "时间范围", selection: $session.range, values: CapacityRange.allCases,
                         minimumWidths: [.day: 72]) { $0.title }
                .frame(width: min(310, max(240, width - 320))).layoutPriority(1)
            Button { session.selection = nil; session.refresh &+= 1 } label: {
                if showProgress { ProgressView().controlSize(.small) }
                else { InstrumentGlyph.refresh.icon(17) }
            }.buttonStyle(AppIconButtonStyle(size: 28)).disabled(showProgress)
                .help(L10n.text("刷新分析")).accessibilityLabel(L10n.text("刷新分析"))
        }.frame(height: 40)
    }

    private func title(_ item: CapacityPool, _ pools: [CapacityPool]) -> String {
        let suffix = item.scope == .constrainedVolume ? " · " + L10n.text("受限卷") : ""
        guard pools.contains(where: { $0.name == item.name && $0.scope == item.scope && $0.id != item.id }) else {
            return item.name + suffix
        }
        return item.name + suffix + " · " + String(item.id.suffix(6))
    }

    private var status: String {
        if !history.configuration.isEnabled { return L10n.text("历史保存已关闭") }
        if !collecting { return L10n.text("采集已停止") }
        switch history.storageInfo.state {
        case .unavailable: return L10n.text("历史数据库不可用")
        case .paused: return L10n.text("已暂停历史保存")
        case .nearingLimit: return L10n.text("接近空间上限")
        default: return L10n.text("保留时间") + " · " + history.configuration.retention.localizedTitle
        }
    }

    private var recording: Bool {
        guard collecting, history.configuration.isEnabled else { return false }
        switch history.storageInfo.state {
        case .paused, .unavailable: return false
        default: return true
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            InstrumentGlyph.history.illustration(19)
            Text(status).foregroundStyle(InstrumentInk.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let openSettings {
                Button(action: openSettings) { InstrumentGlyph.preferences.label(L10n.text("打开数据设置"), size: 14) }
            }
            if let openMap {
                Button(action: openMap) { InstrumentGlyph.map.label(L10n.text("打开空间地图"), size: 14) }
            }
        }.buttonStyle(AppActionButtonStyle(kind: .secondary, size: .compact))
            .padding(.horizontal, 3)
    }

    private func empty(hasPool: Bool) -> some View {
        VStack(spacing: 10) {
            InstrumentArtwork("history", width: 142, height: 104).accessibilityHidden(true)
            Text(L10n.text(session.failed ? "无法读取历史分析" : hasPool ? "该磁盘在此期间没有可用采样" : "尚无容量记录"))
                .font(.headline)
            if !session.failed && (recording || !history.configuration.isEnabled) {
                Text(L10n.text(history.configuration.isEnabled ? "每 5 分钟记录一次容量。空白处没有记录。" : "没有已保存的记录。可在设置的“数据与隐私”中开启监测历史。"))
                    .font(.callout).foregroundStyle(InstrumentInk.secondary)
            }
        }.multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 320)
    }

    private func placeholder(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            metrics(nil, nil, compact: compact)
            RoundedRectangle(cornerRadius: 8).fill(InstrumentInk.track).frame(height: CapacityChart.height)
            Capsule().fill(InstrumentInk.track).frame(maxWidth: 286).frame(height: 12).frame(height: 28)
        }.disabled(true).accessibilityElement(children: .ignore).accessibilityLabel(L10n.text("正在加载历史分析"))
    }

    private func overview(_ plot: CapacityPlot, changing: Bool, compact: Bool) -> some View {
        let report = plot.report
        let span = session.selection ?? 0...(report.rows.count - 1)
        return VStack(alignment: .leading, spacing: 12) {
            metrics(report, span, compact: compact)
            if report.sampleCount == 1, let row = report.rows.first {
                singleReading(row)
            } else {
                CapacityChart(plot: plot, metric: session.metric, span: $session.selection, focused: $chartFocused, preview: preview)
                    .disabled(changing)
                chartFooter(report, span: span, changing: changing)
            }
        }
    }

    // A single point at the far edge of a blank chart hides the useful part of
    // the first reading. Show the actual split until two samples can be compared.
    private func singleReading(_ row: CapacityBucket) -> some View {
        let available = session.metric == .free
        let bytes = available ? row.lastFree : row.used
        return VStack(spacing: 8) {
            MemoryDonut(used: bytes.magnitude, total: row.total.magnitude, color: InstrumentInk.accent)
                .frame(width: 104, height: 104)
                .overlay {
                    VStack(spacing: 2) {
                        Text(L10n.percent(Double(bytes) / Double(row.total), fractionDigits: 2))
                            .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                        Text(available ? CapacityMetric.free.title : CapacityMetric.used.title)
                            .font(.caption).foregroundStyle(InstrumentInk.secondary)
                    }.frame(width: 84).lineLimit(1).minimumScaleFactor(0.7)
                }.padding(.bottom, 12)
            Text(L10n.format("最近采样 %@", capacityTime(row.start, row.end))).font(.headline)
            Text(session.failed ? L10n.text("刷新失败，保留上次结果") : L10n.text("有两次采样后即可查看空间变化。"))
                .foregroundStyle(InstrumentInk.secondary).font(.callout)
        }.frame(maxWidth: .infinity, minHeight: CapacityChart.height + 40)
    }

    private func chartFooter(_ report: CapacityReport, span: ClosedRange<Int>, changing: Bool) -> some View {
        HStack(spacing: 8) {
            if changing && showProgress {
                Text(L10n.text("正在刷新历史记录"))
            } else if session.selection != nil {
                Text(capacityTime(report.rows[span.lowerBound].start, report.rows[span.upperBound].end))
                    .monospacedDigit().foregroundStyle(InstrumentInk.strong)
                Spacer(minLength: 0)
                Button { session.selection = nil } label: {
                    Label(L10n.text("全部时段"), systemImage: "arrow.uturn.backward")
                        .padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
                }.buttonStyle(SegmentPressStyle()).foregroundStyle(InstrumentInk.accent)
            } else {
                if session.failed {
                    Text(L10n.text("刷新失败，保留上次结果")).foregroundStyle(InstrumentInk.caution)
                } else {
                    Text(note(report, span)).lineLimit(2).minimumScaleFactor(0.84)
                }
                Spacer(minLength: 0)
                if report.rows.count > 1 {
                    Text(L10n.text("拖选查看区间")).lineLimit(1).layoutPriority(1)
                        .help(L10n.text("悬停查看采样，拖动选区对照同期磁盘活动。"))
                }
            }
        }.font(.caption).foregroundStyle(InstrumentInk.secondary).frame(minHeight: 28)
    }

    private func details(_ report: CapacityReport?, width: CGFloat) -> some View {
        let sideBySide = width >= 772
        let layout = sideBySide ? AnyLayout(HStackLayout(alignment: .top, spacing: 14))
            : AnyLayout(VStackLayout(spacing: 14))
        let span = session.selection
        return layout {
            VStack(alignment: .leading, spacing: 12) {
                if sideBySide {
                    heading(.overview, L10n.text(span == nil ? "占用概览" : "占用变化"))
                }
                facts(report, selection: span, stacked: sideBySide)
                if span == nil, let days = report?.forecastDays, recording, !session.failed {
                    InstrumentGlyph.clock.label(L10n.format("按近期稳定增速，预计约 %@ 天后用尽空间。", L10n.number(days)))
                        .font(.callout).foregroundStyle(InstrumentInk.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: sideBySide ? 212 : 44, alignment: .topLeading)
            .glassSurface(padding: 16)
            .frame(width: sideBySide ? min(370, width * 0.34) : nil)

            ZStack(alignment: .topLeading) {
                if let report, let span {
                    CapacityActivityView(history: history, start: report.rows[span.lowerBound].start,
                                         end: report.rows[span.upperBound].end,
                                         note: report.hasGap(in: span) ? note(report, span) : nil)
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                } else {
                    changes(report).transition(.asymmetric(insertion: .opacity, removal: .identity))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 212, alignment: .topLeading)
            .animation(reduced ? nil : InstrumentDesign.Motion.disclosure, value: span != nil)
            .glassSurface(padding: 16)
        }
    }

    private func heading(_ glyph: InstrumentGlyph, _ title: String) -> some View {
        HStack(spacing: 8) {
            glyph.illustration(26)
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
        }.frame(height: 28)
    }

    private func note(_ report: CapacityReport, _ span: ClosedRange<Int>) -> String {
        let stale = session.selection == nil && report.now.timeIntervalSince(report.rows[span.upperBound].end) > 600
        let prefix = stale ? L10n.format("最近采样 %@", L10n.relativeDate(report.rows[span.upperBound].end)) + " · " : ""
        if report.resized(in: span) { return prefix + L10n.text("容量发生变化，无法比较区间净增长。") }
        if report.hasGap(in: span) { return prefix + L10n.text("空白处没有记录。净增长按首末两次采样计算。") }
        if stale { return L10n.format("最近采样 %@", L10n.relativeDate(report.rows[span.upperBound].end)) }
        return capacityTime(report.rows[span.lowerBound].start, report.rows[span.upperBound].end)
    }

    private func metrics(_ report: CapacityReport?, _ span: ClosedRange<Int>?, compact: Bool) -> some View {
        let row = span.flatMap { report?.rows[$0.upperBound] }
        let delta = span.flatMap { report?.growth(in: $0) }
        return HStack(spacing: compact ? 4 : 10) {
            ForEach(CapacityMetric.allCases, id: \.self) { metric in
                let selected = session.metric == metric
                Button { session.metric = metric } label: {
                    value(metric.title, glyph: metric.glyph, text: row.map { item in
                        switch metric {
                        case .utilization: L10n.percent(item.fraction, fractionDigits: 2)
                        case .used: ByteRateFormatter.bytes(item.used.magnitude)
                        case .free: ByteRateFormatter.bytes(item.lastFree.magnitude)
                        }
                    }, compact: compact, active: selected)
                    .background {
                        if selected {
                            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                            shape.fill(InstrumentInk.meter.opacity(0.095))
                                .overlay(shape.strokeBorder(InstrumentInk.meter.opacity(0.26), lineWidth: 0.8))
                                .matchedGeometryEffect(id: "metric", in: metricGroup).transition(.identity)
                        }
                    }
                }.buttonStyle(SegmentPressStyle()).accessibilityAddTraits(selected ? .isSelected : [])
                    .help(L10n.format("查看%@", metric.title))
            }
            Divider().frame(height: 38)
            value(L10n.text("净增长"), glyph: .history, text: report == nil ? nil : (delta.map(signedSpace) ?? "—"),
                  compact: compact, active: false)
        }
        .animation(reduced ? nil : InstrumentDesign.Motion.selection, value: session.metric)
    }

    private func value(_ label: String, glyph: InstrumentGlyph, text: String?, compact: Bool, active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: compact ? 4 : 6) {
                glyph.illustration(compact ? 18 : 22)
                Text(label).font(.system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.76)
                    .foregroundStyle(active ? InstrumentInk.accent : InstrumentInk.secondary)
            }
            if let text {
                let parts = text.split(separator: " ", maxSplits: 1)
                DataValue(value: parts.first.map(String.init) ?? text, unit: parts.count > 1 ? String(parts[1]) : nil,
                          size: compact ? 20 : 26, color: active ? InstrumentInk.accent : InstrumentInk.strong,
                          weight: .semibold)
                    .animation(reduced || session.selection != nil ? nil : InstrumentDesign.Motion.feedback, value: text)
            } else { Capsule().fill(InstrumentInk.track).frame(maxWidth: 80).frame(height: compact ? 19 : 25) }
        }
        .padding(.horizontal, compact ? 7 : 14)
        .frame(maxWidth: .infinity, minHeight: compact ? 62 : 76, alignment: .leading)
        .contentShape(Rectangle()).accessibilityElement(children: .combine)
    }

    private func facts(_ report: CapacityReport?, selection: ClosedRange<Int>?, stacked: Bool) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            if let selection, let report {
                let first = report.rows[selection.lowerBound], last = report.rows[selection.upperBound]
                let startUsed = first.total - first.firstFree
                fact(L10n.text("空间利用率"), L10n.percent(last.fraction, fractionDigits: 2), stacked: stacked,
                     before: first.start != last.end ? L10n.percent(Double(startUsed) / Double(first.total), fractionDigits: 2) : nil)
                Divider()
                fact(L10n.text("已用"), ByteRateFormatter.bytes(last.used.magnitude), stacked: stacked,
                     before: first.start != last.end ? ByteRateFormatter.bytes(startUsed.magnitude) : nil)
                Divider()
                fact(L10n.text("可用空间"), ByteRateFormatter.bytes(last.lastFree.magnitude), stacked: stacked,
                     before: first.start != last.end ? ByteRateFormatter.bytes(first.firstFree.magnitude) : nil)
            } else {
                let day = (report?.range ?? session.range) == .day
                fact(day ? L10n.text("最高利用率") : L10n.text("日均净增长"),
                     day ? report?.peakUtilization.map { L10n.percent($0, fractionDigits: 2) } : report?.dailyGrowth.map(signedSpace),
                     stacked: stacked, loading: report == nil)
                Divider()
                fact(L10n.text("最低可用空间"), report?.minimumFree.map { ByteRateFormatter.bytes($0.magnitude) },
                     stacked: stacked, loading: report == nil)
                Divider()
                if day {
                    fact(L10n.text("采样次数"), report.map { L10n.number($0.sampleCount) }, stacked: stacked, loading: report == nil)
                } else {
                    fact(L10n.text("最大单日增长"), report?.largestDay.map(signedSpace), stacked: stacked, loading: report == nil)
                        .help(L10n.text("仅统计采样覆盖至少 80% 的完整自然日。"))
                }
            }
        }.frame(height: stacked ? 172 : 44)
    }

    private func fact(_ title: String, _ value: String?, stacked: Bool, before: String? = nil, loading: Bool = false) -> some View {
        let layout = stacked ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
        return layout {
            Text(title).font(stacked ? .callout : .caption).foregroundStyle(InstrumentInk.secondary)
            if stacked { Spacer(minLength: 0) }
            if loading { Capsule().fill(InstrumentInk.track).frame(maxWidth: 76).frame(height: 15) }
            else {
                HStack(spacing: 5) {
                    if let before { Text(before + " →").foregroundStyle(InstrumentInk.secondary) }
                    Text(value ?? "—").fontWeight(.semibold)
                }.font(.system(size: stacked && before == nil ? 16 : 13)).monospacedDigit()
            }
        }.lineLimit(1).minimumScaleFactor(0.72)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private func changes(_ report: CapacityReport?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            heading(.clock, L10n.text("变化最大的时段")).padding(.bottom, 4)
            if let report, let largest = report.changes.first {
                ForEach(report.changes) { change in
                    let time = capacityTime(report.rows[change.span.lowerBound].start, report.rows[change.span.upperBound].end)
                    let share = Double(change.growth.magnitude) / Double(largest.growth.magnitude)
                    Button {
                        preview = nil
                        session.selection = change.span
                        chartFocused = true
                    } label: {
                        HStack(spacing: 10) {
                            Text(time).frame(width: 208, alignment: .leading)
                            GeometryReader { geo in
                                Capsule().fill(InstrumentInk.track).overlay(alignment: .leading) {
                                    Capsule().fill(change.growth > 0 ? InstrumentInk.copper : InstrumentInk.jade)
                                        .frame(width: max(2, geo.size.width * share))
                                }
                            }.frame(minWidth: 20, maxWidth: .infinity, minHeight: 5, maxHeight: 5).accessibilityHidden(true)
                            Text(signedSpace(change.growth)).fontWeight(.semibold).frame(width: 88, alignment: .trailing)
                                .foregroundStyle(change.growth > 0 ? InstrumentInk.caution : InstrumentInk.positive)
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                                .foregroundStyle(InstrumentInk.secondary).frame(width: 10).accessibilityHidden(true)
                        }.font(.callout.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.72)
                            .padding(.horizontal, 6).frame(height: 32).contentShape(Rectangle())
                    }.buttonStyle(SidebarItemStyle(indicator: false)).help(L10n.text("查看同期磁盘活动"))
                        .onHover { inside in
                            if inside { preview = change.span }
                            else if preview == change.span { preview = nil }
                        }
                        .accessibilityLabel([time, L10n.text("净增长"), signedSpace(change.growth)].joined(separator: " · "))
                        .accessibilityHint(L10n.text("查看同期磁盘活动"))
                }
            } else if report == nil {
                ForEach(0..<5, id: \.self) { _ in
                    HStack(spacing: 10) {
                        Capsule().fill(InstrumentInk.track).frame(width: 160, height: 12).frame(width: 208, alignment: .leading)
                        Capsule().fill(InstrumentInk.track).frame(height: 5)
                        Capsule().fill(InstrumentInk.track).frame(width: 70, height: 12).frame(width: 108, alignment: .trailing)
                    }.padding(.horizontal, 6).frame(height: 32)
                }
            } else {
                Text(L10n.text("尚无可比较的空间变化"))
                    .font(.callout).foregroundStyle(InstrumentInk.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.onDisappear { preview = nil }
    }
}

private struct CapacityActivityView: View {
    let history: HistoryModel
    let start, end: Date
    let note: String?
    @Environment(\.instrumentReduceMotion) private var reduced
    @Environment(\.isCachedPageActive) private var active
    @State private var result: CapacityActivity?
    @State private var failed = false
    @State private var loaded: ClosedRange<Date>?

    var body: some View {
        let key = active ? start...end : nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                InstrumentGlyph.drive.illustration(26)
                Text(L10n.text("磁盘活动")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if loaded == key, let result, let a = result.start, let b = result.end, a != start || b != end {
                    Text(capacityTime(a, b)).font(.caption.monospacedDigit()).foregroundStyle(InstrumentInk.secondary)
                        .lineLimit(1).minimumScaleFactor(0.72)
                }
            }
            if let note { Text(note).font(.caption).foregroundStyle(InstrumentInk.secondary) }
            if let key, loaded == key {
                if let result, result.start != nil, result.end != nil {
                    DeviceComparisonView(rows: result.comparison, deviceID: nil)
                    Divider().padding(.vertical, 4)
                    Text(L10n.text("同期应用写入 · 所有磁盘")).font(.callout.weight(.semibold))
                    ForEach(result.writers) { item in
                        HStack {
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(ByteRateFormatter.bytes(item.bytes)).monospacedDigit()
                        }.font(.callout)
                    }
                    if result.writers.isEmpty { Text(L10n.text("没有可用的同期写入明细")).font(.callout) }
                    Text(L10n.text("仅列出保留的应用明细，部分时段可能缺失。无法据此确认目标磁盘。"))
                        .font(.caption).foregroundStyle(InstrumentInk.secondary)
                } else { Text(L10n.text(failed ? "无法读取历史分析" : "没有可用的同期写入明细")) }
            } else {
                Text(L10n.text("正在核对同期活动")).font(.callout).foregroundStyle(InstrumentInk.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: loaded == key)
            .task(id: key) {
                guard let key else { return }
                do {
                    try await Task.sleep(for: .milliseconds(120))
                    guard let db = history.database else { throw CocoaError(.fileReadUnknown) }
                    let value = try await db.capacityActivity(from: start, to: end)
                    try Task.checkCancellation()
                    result = value
                    failed = false
                } catch {
                    guard !Task.isCancelled else { return }
                    failed = true
                    result = nil
                }
                loaded = key
            }
    }
}
