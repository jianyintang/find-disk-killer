import AppKit
import Charts
import FindDiskKillerCore
import SwiftUI

struct DiskTraceReportView: View {
    let session: DiskTraceSession
    let coordinator: DiskTraceCoordinator
    @State private var model = DiskTraceReportModel()
    @Environment(\.openWindow) private var openWindow
    @State private var exportsFullPaths = false
    @State private var showingTimeRange = false
    @State private var showingReportInfo = false
    @State private var rangeStart = Date()
    @State private var rangeEnd = Date()
    @State private var exportBusy = false
    @State private var exportError: String?
    @State private var chartStart: Date?
    @State private var keyboardReset: Task<Void,Never>?
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    init(session: DiskTraceSession, coordinator: DiskTraceCoordinator, model: DiskTraceReportModel = DiskTraceReportModel()) {
        self.session = session; self.coordinator = coordinator
        _model = State(initialValue:model)
    }

    var body: some View {
        @Bindable var model = model
        GeometryReader { windowGeometry in
            VStack(spacing:0) {
                header
                Divider()
                filters(availableWidth:windowGeometry.size.width)
                Divider()
                HStack(spacing:0) {
                    navigation
                    Divider()
                    GeometryReader { geometry in
                        HStack(spacing:0) {
                            mainContent
                                .frame(maxWidth:.infinity,maxHeight:.infinity)
                            if model.selected != nil && geometry.size.width >= 1_100 {
                                Divider()
                                detail.frame(width:330)
                            }
                        }
                        .overlay(alignment:.trailing) {
                            if model.selected != nil && geometry.size.width < 1_100 {
                                detail.frame(width:360)
                                    .background {
                                        if visualEffectLevel.usesSurfaceMaterial { StaticGlassMaterial(cornerRadius:0) }
                                        else { InstrumentDesign.Palette.canvasRaised }
                                    }
                                    .overlay(alignment:.leading) { Divider() }
                                    .visualEffectShadow(color:.black.opacity(0.12),radius:12,x:-4,y:0)
                            }
                        }
                    }
                }
                Divider()
                footer
            }
        }
        .frame(minWidth:960,minHeight:680)
        .background(InstrumentCanvas())
        .navigationTitle(session.name + " · " + L10n.text("磁盘追踪报告"))
        .task { session.start(); model.refresh(repository:session.repository,force:true) }
        .onChange(of:session.revision) { _,_ in
            model.refreshMetrics(repository:session.repository)
            model.refresh(repository:session.repository,force:!session.isActive)
        }
        .onChange(of:model.page) { _,_ in
            if model.page != .events { model.clearDiagnosticsForAnalysis() }
            model.query.page = 0; model.selected = nil; model.refresh(repository:session.repository,force:true)
        }
        .onChange(of:model.query) { previous,_ in model.queryChanged(repository:session.repository,previous:previous) }
        .onChange(of:model.applicationGrouping) { _,_ in model.refresh(repository:session.repository,force:true) }
        .onChange(of:model.flatDirectories) { _,_ in model.refresh(repository:session.repository,force:true) }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in session.refreshApproval() }
        .background { DiskTraceWindowRegistration(session:session) }
        .alert(L10n.text("报告操作失败"),isPresented:Binding(get:{ exportError != nil },set:{ if !$0 { exportError = nil } })) {
            Button(L10n.text("好"),role:.cancel) { exportError = nil }
        } message: { Text(exportError ?? "") }
    }

    private var header: some View {
        InstrumentPageHeader("磁盘追踪报告",subtitle:session.report?.target.kind == .physicalDisk ? "物理磁盘 · 所有已映射卷" : "已选择卷 · 文件请求") {
            VStack(alignment:.trailing,spacing:InstrumentDesign.Spacing.compact) {
                HStack(spacing:InstrumentDesign.Spacing.related) {
                    Label(session.name,systemImage:session.report?.target.kind == .physicalDisk ? "internaldrive" : "externaldrive")
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth:240,alignment:.trailing).help(session.name)
                    if let report = session.report {
                        Text(L10n.date(report.startedAt,date:.omitted,time:.standard))
                    }
                    Button { showingReportInfo = true } label: { Image(systemName:"info.circle") }
                        .buttonStyle(AppIconButtonStyle(size:26,isFramed:false))
                        .help(L10n.text("报告信息")).accessibilityLabel(L10n.text("报告信息"))
                        .popover(isPresented:$showingReportInfo) { reportInfo }
                }.font(.caption).foregroundStyle(.secondary)
                HStack(spacing:InstrumentDesign.Spacing.related) {
                    if session.isActive { ProgressView().controlSize(.small) }
                    Label(session.localizedState,systemImage:hasQualityWarning ? "exclamationmark.shield" : (session.isActive ? "waveform.path" : "checkmark.shield"))
                        .font(.caption).foregroundStyle(hasQualityWarning ? InstrumentDesign.ColorRole.warning : Color.secondary)
                        .lineLimit(1).help(L10n.text("数据质量与已知限制"))
                    if session.isActive {
                        Button { session.requestStop() } label: { Label(L10n.text("停止追踪"),systemImage:"stop.fill") }
                            .buttonStyle(AppActionButtonStyle(kind:.destructive,size:.compact))
                            .disabled(["stopping","draining","finalizing","stopUnconfirmed"].contains(session.state))
                    } else if let launch = session.launch {
                        Button {
                            let next = coordinator.create(launch)
                            openWindow(id:"disk-trace-report",value:next.id)
                        } label: { Label(L10n.text("再次追踪"),systemImage:"record.circle") }
                            .buttonStyle(AppActionButtonStyle(kind:.primary,size:.compact))
                    }
                    Button { performExport(.report) } label: { Label(L10n.text("保存报告"),systemImage:"square.and.arrow.down") }
                        .buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
                        .disabled(session.repository == nil || exportBusy)
                        .keyboardShortcut("s",modifiers:.command)
                    Menu {
                        Button(L10n.text("导出 PDF 摘要")) { performExport(.pdf) }
                        Button(L10n.text("导出全部匹配事件 CSV")) { performExport(.csv) }
                        Divider()
                        Toggle(L10n.text("导出完整路径"),isOn:$exportsFullPaths)
                    } label: { Image(systemName:"square.and.arrow.up").frame(width:30,height:30) }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help(L10n.text("导出")).accessibilityLabel(L10n.text("导出"))
                    .disabled(session.repository == nil || exportBusy)
                }.fixedSize(horizontal:true,vertical:false)
            }
        }
    }

    private func filters(availableWidth:CGFloat) -> some View {
        @Bindable var model = model
        return VStack(alignment:.leading,spacing:8) {
            if availableWidth >= 1_100 {
                HStack(spacing:InstrumentDesign.Spacing.related) {
                    scopeFilters
                    searchFilter.frame(minWidth:240)
                    clearFilters
                }
            } else {
                VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.related) {
                    scopeFilters
                    HStack(spacing:InstrumentDesign.Spacing.related) {
                        searchFilter
                        clearFilters
                    }
                }
            }
            if model.query.processID != nil || model.query.applicationID != nil || model.query.directory != nil || model.query.file != nil || model.query.start != nil || model.query.diagnosticReason != nil {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:8) {
                        if let value = model.query.diagnosticReason { chip(qualityText(value)) { model.query.diagnosticReason = nil } }
                        if let value = model.query.processID { chip(model.filterNames[value] ?? value) { model.query.processID = nil } }
                        if let value = model.query.applicationID { chip(model.filterNames[value] ?? value) { model.query.applicationID = nil } }
                        if let value = model.query.directory { chip(value) { model.query.directory = nil } }
                        if let value = model.query.file { chip(value) { model.query.file = nil } }
                        if let start = model.query.start {
                            chip(L10n.date(start,date:.omitted,time:.standard) + " – " + L10n.date(model.query.end ?? Date(),date:.omitted,time:.standard)) {
                                model.query.start = nil;model.query.end = nil
                            }
                        }
                    }
                }
            }
        }.padding(.horizontal,InstrumentDesign.Spacing.page).padding(.vertical,InstrumentDesign.Spacing.related)
    }
    private var scopeFilters: some View {
        @Bindable var model = model
        return HStack(spacing:InstrumentDesign.Spacing.related) {
            Button(action:model.back) { Image(systemName:"chevron.left") }
                .buttonStyle(AppIconButtonStyle(size:30))
                .disabled(!model.canGoBack).help(L10n.text("返回上一步筛选"))
                .accessibilityLabel(L10n.text("返回上一步筛选"))
            GlassSegmentedControl("事件层级",selection:$model.query.layer) {
                Text(L10n.text("文件请求")).tag("request")
                Text(L10n.text("底层 I/O 事件")).tag("device")
                if model.page == .events { Text(L10n.text("全部层级")).tag("all") }
            }.fixedSize(horizontal:true,vertical:false).help(L10n.text("事件层级"))
            Picker(L10n.text("读写方向"),selection:Binding(get:{model.query.direction ?? "all"},set:{model.query.direction = $0 == "all" ? nil : $0;model.query.page = 0})) {
                Text(L10n.text("全部方向")).tag("all")
                Text(L10n.text("读取")).tag("read")
                Text(L10n.text("写入")).tag("write")
                Text(L10n.text("元数据")).tag("metadata")
            }.pickerStyle(.menu).labelsHidden().fixedSize().help(L10n.text("读写方向"))
            Button {
                rangeStart = model.query.start ?? session.report?.startedAt ?? Date()
                rangeEnd = model.query.end ?? session.report?.endedAt ?? session.report?.snapshotAt ?? Date()
                showingTimeRange = true
            } label: { Label(L10n.text("时间范围"),systemImage:"calendar") }
            .buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
            .popover(isPresented:$showingTimeRange) {
                VStack(alignment:.leading,spacing:14) {
                    Text(L10n.text("时间范围")).font(.headline)
                    DatePicker(L10n.text("开始时间"),selection:$rangeStart,displayedComponents:[.date,.hourAndMinute])
                    DatePicker(L10n.text("结束时间"),selection:$rangeEnd,displayedComponents:[.date,.hourAndMinute])
                    HStack {
                        Button(L10n.text("恢复全程")) { model.query.start = nil; model.query.end = nil; showingTimeRange = false }
                            .buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
                        Spacer()
                        Button(L10n.text("应用筛选")) { model.selectTime(start:rangeStart,end:rangeEnd); showingTimeRange = false }
                            .buttonStyle(AppActionButtonStyle(kind:.primary,size:.compact))
                            .disabled(rangeStart >= rangeEnd).keyboardShortcut(.defaultAction)
                    }
                }.padding(20).frame(width:390)
            }
        }.fixedSize(horizontal:true,vertical:false)
    }
    private var searchFilter: some View {
        @Bindable var model = model
        return TextField(L10n.text("搜索路径、进程或操作"),text:$model.query.search)
            .textFieldStyle(.roundedBorder)
    }
    @ViewBuilder private var clearFilters: some View {
        if model.hasFilters {
            Button(L10n.text("清除筛选"),action:model.reset)
                .buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact)).fixedSize()
        }
    }
    private func chip(_ text: String, action:@escaping ()->Void) -> some View {
        HStack(spacing:6) {
            Text(text).lineLimit(1).truncationMode(.middle)
            Button(action:action) { Image(systemName:"xmark.circle.fill") }.buttonStyle(.plain)
                .accessibilityLabel(L10n.text("移除此筛选"))
        }.font(.caption).padding(.horizontal,9).padding(.vertical,5)
            .background(Color.primary.opacity(0.06),in:RoundedRectangle(cornerRadius:InstrumentDesign.Radius.control))
            .overlay { RoundedRectangle(cornerRadius:InstrumentDesign.Radius.control).strokeBorder(Color.primary.opacity(0.1),lineWidth:InstrumentDesign.Stroke.hairline) }
            .help(text)
    }
    private var navigation: some View {
        VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.compact) {
            ForEach(DiskTracePage.allCases) { page in
                Button { model.page = page } label: {
                    Label(page.title,systemImage:page.symbol)
                        .symbolRenderingMode(.hierarchical).font(.system(size:14))
                        .frame(maxWidth:.infinity,minHeight:38,alignment:.leading)
                        .padding(.horizontal,10)
                        .background(model.page == page ? Color.primary.opacity(0.11) : .clear,in:RoundedRectangle(cornerRadius:InstrumentDesign.Radius.control))
                        .overlay {
                            if model.page == page {
                                RoundedRectangle(cornerRadius:InstrumentDesign.Radius.control)
                                    .strokeBorder(Color.primary.opacity(0.1),lineWidth:0.5)
                            }
                        }
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(model.page == page ? .isSelected : [])
            }
            Spacer()
        }.padding(InstrumentDesign.Spacing.related).frame(width:188)
            .frame(maxHeight:.infinity)
            .background {
                InstrumentDesign.Palette.sidebarTint
                if visualEffectLevel.usesSurfaceMaterial { StaticGlassMaterial(cornerRadius:0).opacity(0.8) }
            }
    }
    private var reportInfo: some View {
        VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.section) {
            SectionHeading("报告信息")
            if let report = session.report {
                Text(report.target.name).font(.callout.weight(.semibold))
                Text(report.target.mounts.map(\.path).joined(separator:"\n"))
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
            Text(L10n.text("请求量与物理设备吞吐使用不同口径，不可相加。"))
            Text(L10n.text("请求读取与写入排名仅覆盖已捕获、已确认归属的成功请求。"))
            Text(L10n.text("未观察到事件不等于磁盘没有 I/O；请检查数据质量或调整筛选。"))
        }.font(.caption).foregroundStyle(.secondary)
            .padding(InstrumentDesign.Spacing.page).frame(width:360,alignment:.leading)
    }

    @ViewBuilder private var mainContent: some View {
        VStack(spacing:0) {
            if let issue = session.issue {
                Label(issue,systemImage:"exclamationmark.triangle").font(.callout)
                    .padding(InstrumentDesign.Spacing.related).frame(maxWidth:.infinity,alignment:.leading)
                    .background(InstrumentDesign.ColorRole.warning.opacity(0.08))
            }
            if session.state == "approval" {
                VStack(alignment:.leading,spacing:8) {
                    Text(L10n.text("授权后将自动继续这次追踪")).font(.headline)
                    Button(L10n.text("打开登录项设置"),action:session.helper.openLoginItemsSettings)
                        .buttonStyle(AppActionButtonStyle(kind:.primary,size:.compact))
                }.padding(18).frame(maxWidth:.infinity,alignment:.leading)
            }
            if let error = model.error {
                HStack {
                    Text(error)
                    Button(L10n.text("重试")) { model.refresh(repository:session.repository,force:true) }
                        .buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
                }.padding(InstrumentDesign.Spacing.section)
            }
            switch model.page {
            case .overview: overview
            case .directories,.processes,.files: ranking
            case .timeline: timeline
            case .events: eventPage
            }
        }
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.section) {
                metrics
                VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.related) {
                    SectionHeading("时间分析") { chartLegend }
                    chart(model.points).frame(height:170)
                }.glassSurface()
                LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],alignment:.leading,spacing:InstrumentDesign.Spacing.section) {
                    topList("读取最多的目录",items:model.topReadDirectories,dimension:.directory,read:true)
                    topList("写入最多的目录",items:model.topWriteDirectories,dimension:.directory,read:false)
                    topList("读取最多的进程",items:model.topReadProcesses,dimension:.process,read:true)
                    topList("写入最多的进程",items:model.topWriteProcesses,dimension:.process,read:false)
                }
                if model.query.layer == "request", let first = model.topWriteProcesses.first, model.rankedTotals.writeBytes > 0 {
                    Text(L10n.format("%@ 贡献了当前筛选中 %@ 的已归属写入。",first.name,L10n.percent(Double(first.writeBytes)/Double(model.rankedTotals.writeBytes),fractionDigits:1)))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if model.totals.events == 0 && !model.loading { emptyState }
            }.padding(InstrumentDesign.Spacing.page)
        }
    }
    private var metrics: some View {
        LazyVGrid(columns:Array(repeating:GridItem(.flexible(),alignment:.leading),count:3),alignment:.leading,spacing:InstrumentDesign.Spacing.section) {
            metric(model.query.layer == "request" ? "请求读取" : "底层读取",value:ByteRateFormatter.bytes(model.totals.readBytes),symbol:"arrow.down",color:InstrumentDesign.ColorRole.diskRead)
            metric(model.query.layer == "request" ? "请求写入" : "底层写入",value:ByteRateFormatter.bytes(model.totals.writeBytes),symbol:"arrow.up",color:InstrumentDesign.ColorRole.diskWrite)
            metric("活跃进程 / 文件",value:L10n.number(Int(model.totals.processCount)) + " / " + L10n.number(Int(model.totals.fileCount)),symbol:"square.stack.3d.up",color:.secondary)
            metric("平均读取 / 写入",value:averageText,symbol:"speedometer",color:.secondary)
            HStack(spacing:InstrumentDesign.Spacing.related) {
                Image(systemName:"waveform.path").font(.system(size:13,weight:.semibold))
                    .foregroundStyle(.secondary).frame(width:22,height:22)
                    .background(Color.secondary.opacity(0.12),in:RoundedRectangle(cornerRadius:5))
                VStack(alignment:.leading,spacing:2) {
                    Text(L10n.text("1 秒峰值 · 读 / 写")).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing:4) {
                        peakButton(read:true)
                        Text("/").foregroundStyle(.secondary)
                        peakButton(read:false)
                    }
                }
                .frame(maxWidth:.infinity,alignment:.leading)
            }
            metric("元数据事件 / 字节未知事件",value:L10n.number(Int(model.totals.metadataEvents)) + " / " + L10n.number(Int(model.totals.unknownBytes)),symbol:"doc.text.magnifyingglass",color:.secondary)
        }
        .glassSurface()
        .redacted(reason:model.loading ? .placeholder : [])
        .accessibilityHidden(model.loading)
    }
    private var averageText: String {
        let duration = max(0.001,(model.query.end ?? session.report?.endedAt ?? (session.state == "snapshot" ? session.report?.snapshotAt : nil) ?? Date()).timeIntervalSince(model.query.start ?? session.report?.startedAt ?? Date()))
        return ByteRateFormatter.rate(Double(model.totals.readBytes)/duration) + " / " + ByteRateFormatter.rate(Double(model.totals.writeBytes)/duration)
    }
    private func peakButton(read: Bool) -> some View {
        let peak = model.points.max { (read ? $0.readBytes : $0.writeBytes) < (read ? $1.readBytes : $1.writeBytes) }
        return Button {
            if let peak { model.selectTime(start:peak.date,end:peak.date.addingTimeInterval(1));model.page = .timeline }
        } label: {
            Text(ByteRateFormatter.rate(Double(peak.map { read ? $0.readBytes : $0.writeBytes } ?? 0)))
                .font(.system(.body,design:.monospaced,weight:.semibold))
                .foregroundStyle(read ? InstrumentDesign.ColorRole.diskRead : InstrumentDesign.ColorRole.diskWrite)
                .lineLimit(1).minimumScaleFactor(0.72)
        }
            .buttonStyle(.plain).disabled(peak == nil).help(L10n.text("查看峰值时间段"))
    }
    private func metric(_ key:String,value:String,symbol:String,color:Color) -> some View {
        MetricValue(title:key,value:value,symbol:symbol,color:color)
    }
    private func topList(_ key:String,items:[DiskTraceRank],dimension:DiskTraceQuery.Dimension,read:Bool) -> some View {
        VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.related) {
            SectionHeading(key)
            if model.loading {
                ForEach(0..<10,id:\.self) { _ in
                    HStack { RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(height:12); Spacer(minLength:30); RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(width:70,height:12) }.frame(height:18)
                }.accessibilityHidden(true)
            }
            ForEach(items.filter { (read ? $0.readBytes : $0.writeBytes) > 0 }) { row in
                Button {
                    model.filter(row,dimension:dimension,destination:dimension == .directory ? .processes : .directories)
                } label: {
                    HStack {
                        Text(row.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength:8)
                        Text(ByteRateFormatter.bytes(read ? row.readBytes : row.writeBytes)).monospacedDigit()
                            .foregroundStyle(read ? InstrumentDesign.ColorRole.diskRead : InstrumentDesign.ColorRole.diskWrite)
                    }.font(.callout)
                }.buttonStyle(.plain).help(row.name)
            }
            if !model.loading && (items.isEmpty || items.allSatisfy({ (read ? $0.readBytes : $0.writeBytes) == 0 })) {
                Text(L10n.text("尚无匹配活动")).font(.callout).foregroundStyle(.secondary)
            }
        }.frame(maxWidth:.infinity,alignment:.topLeading).glassSurface()
    }

    private var ranking: some View {
        @Bindable var model = model
        return VStack(spacing:0) {
            SectionHeading(model.page.title) {
                if model.page == .directories {
                    Toggle(L10n.text("仅直接访问"),isOn:$model.flatDirectories).toggleStyle(.switch).controlSize(.small)
                }
                if model.page == .processes {
                    Toggle(L10n.text("按应用聚合"),isOn:$model.applicationGrouping).toggleStyle(.switch).controlSize(.small)
                }
                Picker(L10n.text("排序"),selection:$model.query.sort) {
                    Text(L10n.text("总读写量")).tag(DiskTraceQuery.Sort.total)
                    Text(L10n.text("读取")).tag(DiskTraceQuery.Sort.read)
                    Text(L10n.text("写入")).tag(DiskTraceQuery.Sort.write)
                    Text(L10n.text("事件数")).tag(DiskTraceQuery.Sort.events)
                }.pickerStyle(.menu).frame(width:170)
            }.padding(.horizontal,InstrumentDesign.Spacing.page)
                .padding(.vertical,InstrumentDesign.Spacing.section)
            rankHeading
            Divider()
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(model.visibleRows,id:\.0.id) { row,depth,pagers in
                        rankRow(row,depth:depth)
                        Divider()
                        ForEach(pagers,id:\.self) { parent in
                            HStack {
                                Button(L10n.text("上一页子目录")) { model.directoryPages[parent] = max(0,(model.directoryPages[parent] ?? 0)-1);model.refresh(repository:session.repository,force:true) }.disabled((model.directoryPages[parent] ?? 0) == 0)
                                Button(L10n.text("下一页子目录")) { model.directoryPages[parent,default:0] += 1;model.refresh(repository:session.repository,force:true) }.disabled((model.directoryChildren[parent]?.count ?? 0) < 100)
                            }.buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
                                .padding(InstrumentDesign.Spacing.compact)
                        }
                    }
                    if model.loading {
                        ForEach(0..<12,id:\.self) { _ in
                            HStack {
                                RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(height:14)
                                ForEach(0..<5,id:\.self) { _ in RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(width:64,height:12) }
                            }.padding(16)
                        }.accessibilityHidden(true)
                    } else if model.rows.isEmpty { emptyState }
                }
            }
            .onHover { value in model.hovered = value }
            .focusable()
            .onKeyPress(.upArrow) { moveSelection(-1);return .handled }
            .onKeyPress(.downArrow) { moveSelection(1);return .handled }
            .onKeyPress(.return) { model.showSelectedEvents();return .handled }
            Divider()
            pager(count:model.rows.count)
        }
    }
    private var rankHeading: some View {
        HStack {
            Text(L10n.text("路径或来源")).frame(maxWidth:.infinity,alignment:.leading)
            sortHeading("读取",sort:.read).frame(width:100,alignment:.trailing)
            sortHeading("写入",sort:.write).frame(width:100,alignment:.trailing)
            Text(L10n.text("占已归属总量")).frame(width:82,alignment:.trailing)
            sortHeading("事件数",sort:.events).frame(width:70,alignment:.trailing)
            Text(L10n.text("进程数")).frame(width:60,alignment:.trailing)
        }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal,InstrumentDesign.Spacing.page).padding(.vertical,8)
    }
    private func sortHeading(_ key:String,sort:DiskTraceQuery.Sort) -> some View {
        Button(L10n.text(key)) { model.query.sort = sort }.buttonStyle(.plain)
    }
    private func rankRow(_ row:DiskTraceRank,depth:Int) -> some View {
        HStack(spacing:8) {
            if model.page == .directories && !model.flatDirectories {
                Button { model.toggle(row) } label: { Image(systemName:model.expanded.contains(row.id) ? "chevron.down" : "chevron.right").frame(width:16) }
                    .buttonStyle(.plain).accessibilityLabel(L10n.text("展开或折叠目录"))
                    .padding(.leading,CGFloat(min(depth,12))*14)
            }
            Button { model.select(row) } label: {
                VStack(alignment:.leading,spacing:3) {
                    Text(row.name).font(.callout).lineLimit(1).truncationMode(.middle)
                    if model.page == .processes { Text(row.id).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.buttonStyle(.plain).help(row.name)
            Text(ByteRateFormatter.bytes(row.readBytes)).frame(width:100,alignment:.trailing).foregroundStyle(InstrumentDesign.ColorRole.diskRead)
            Text(ByteRateFormatter.bytes(row.writeBytes)).frame(width:100,alignment:.trailing).foregroundStyle(InstrumentDesign.ColorRole.diskWrite)
            Text(L10n.percent(Double(row.totalBytes)/max(1,Double(model.rankedTotals.readBytes)+Double(model.rankedTotals.writeBytes)),fractionDigits:1)).frame(width:82,alignment:.trailing)
            Text(L10n.number(Int(row.events))).frame(width:70,alignment:.trailing)
            Text(L10n.number(Int(row.processes))).frame(width:60,alignment:.trailing)
        }.font(.caption.monospacedDigit()).padding(.horizontal,InstrumentDesign.Spacing.page).padding(.vertical,10)
            .background(model.selected?.id == row.id ? Color.primary.opacity(0.08) : .clear)
            .contentShape(Rectangle()).onTapGesture { model.select(row) }
            .contextMenu {
                Button(L10n.text("查看关联事件")) { model.select(row);model.showSelectedEvents() }
                if model.page == .directories || model.page == .files {
                    Button(L10n.text("复制路径")) { copy(row.id) }
                    Button(L10n.text("在 Finder 中显示")) { reveal(row.id) }
                }
            }
    }
    private func pager(count:Int) -> some View {
        HStack {
            Button(L10n.text("上一页")) { model.query.page = max(0,model.query.page-1) }.disabled(model.query.page == 0)
            Text(L10n.format("第 %@ 页",L10n.number(model.query.page+1))).font(.caption).foregroundStyle(.secondary)
            Button(L10n.text("下一页")) { model.query.page += 1 }.disabled(count < 100)
            Spacer()
            Text(L10n.text("每页 100 条 · 显示分页不影响采集完整性")).font(.caption).foregroundStyle(.secondary)
        }.buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
            .padding(.horizontal,InstrumentDesign.Spacing.page)
            .padding(.vertical,InstrumentDesign.Spacing.related)
    }

    private var timeline: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.section) {
                VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.related) {
                    SectionHeading("时间分析",subtitle:"拖选时间段以联动全部分析") { chartLegend }
                    chart(model.points).frame(height:230)
                }.glassSurface()
                VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.related) {
                    SectionHeading("事件数")
                    Chart(model.points) { point in
                        BarMark(x:.value(L10n.text("时间"),point.date),y:.value(L10n.text("事件数"),point.events))
                            .foregroundStyle(InstrumentDesign.ColorRole.diskRead.opacity(0.74))
                    }.frame(height:110)
                        .overlay { if model.loading { chartSkeleton } }
                }.glassSurface()
                HStack {
                    Button(L10n.text("恢复全程")) { model.query.start = nil;model.query.end = nil }
                        .buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
                    Text(L10n.text("峰值为 1 秒时间桶内已观测字节数；缺口不按零填补。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.related) {
                    SectionHeading("底层物理设备观测",subtitle:"设备计数器包含共享该设备的其他卷，不用于进程物理写入归因。")
                    chart(model.devicePoints,selectable:false).frame(height:180)
                        .overlay { if model.devicePoints.isEmpty && !model.loading { Text(L10n.text("暂无可用的物理设备计数器区间")).font(.callout).foregroundStyle(.secondary) } }
                }.glassSurface()
                LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:InstrumentDesign.Spacing.section) {
                    topList("写入最多的进程",items:model.topWriteProcesses,dimension:.process,read:false)
                    topList("写入最多的目录",items:model.topWriteDirectories,dimension:.directory,read:false)
                }
            }.padding(InstrumentDesign.Spacing.page)
        }
    }
    private var chartLegend: some View {
        HStack(spacing:InstrumentDesign.Spacing.related) {
            Label(L10n.text("读取"),systemImage:"arrow.down").foregroundStyle(InstrumentDesign.ColorRole.diskRead)
            Label(L10n.text("写入"),systemImage:"arrow.up").foregroundStyle(InstrumentDesign.ColorRole.diskWrite)
        }.font(.caption)
    }
    private func chart(_ points:[DiskTracePoint],selectable:Bool = true) -> some View {
        Chart(segmented(points)) { item in
            let point = item.point
            LineMark(x:.value(L10n.text("时间"),point.date),y:.value(L10n.text("字节"),point.readBytes),series:.value(L10n.text("方向"),"read-\(item.segment)"))
                .foregroundStyle(InstrumentDesign.ColorRole.diskRead)
                .lineStyle(StrokeStyle(lineWidth:InstrumentDesign.Stroke.chart))
            LineMark(x:.value(L10n.text("时间"),point.date),y:.value(L10n.text("字节"),point.writeBytes),series:.value(L10n.text("方向"),"write-\(item.segment)"))
                .foregroundStyle(InstrumentDesign.ColorRole.diskWrite)
                .lineStyle(StrokeStyle(lineWidth:InstrumentDesign.Stroke.chart))
        }
        .chartYAxis { AxisMarks { value in AxisGridLine();AxisValueLabel { if let bytes = value.as(UInt64.self) { Text(ByteRateFormatter.bytes(bytes)) } } } }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance:4).onChanged { value in
                        guard selectable,let frame = proxy.plotFrame else { return }
                        let origin = geometry[frame].origin.x
                        if chartStart == nil { chartStart = proxy.value(atX:value.startLocation.x-origin,as:Date.self) }
                    }.onEnded { value in
                        guard selectable,let frame = proxy.plotFrame,let start = chartStart,
                              let end = proxy.value(atX:value.location.x-geometry[frame].origin.x,as:Date.self) else { chartStart = nil;return }
                        chartStart = nil
                        model.selectTime(start:min(start,end),end:max(start,end).addingTimeInterval(1))
                    })
            }
        }
        .accessibilityLabel(L10n.text(selectable ? "读取为灰色，写入为绿色；可选择时间范围" : "读取为灰色，写入为绿色"))
        .overlay { if model.loading { chartSkeleton } }
    }
    private var chartSkeleton: some View {
        VStack(alignment:.leading,spacing:18) {
            RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(width:132,height:12)
            HStack(alignment:.bottom,spacing:12) {
                ForEach(0..<16,id:\.self) { index in
                    RoundedRectangle(cornerRadius:3).fill(.quaternary)
                        .frame(maxWidth:.infinity).frame(height:CGFloat(28 + index % 5 * 14))
                }
            }.frame(maxHeight:.infinity,alignment:.bottom)
        }.padding(18).frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(InstrumentDesign.Palette.canvasRaised,in:RoundedRectangle(cornerRadius:InstrumentDesign.Radius.panel))
            .accessibilityHidden(true).allowsHitTesting(false)
    }

    private struct ChartPoint: Identifiable {
        let point: DiskTracePoint
        let segment: Int
        var id: Int64 { point.id }
    }
    private func segmented(_ points:[DiskTracePoint]) -> [ChartPoint] {
        var segment = 0; var previous: Int64?
        return points.map { point in
            if let previous, point.second > previous + 1 { segment += 1 }
            previous = point.second
            return ChartPoint(point:point,segment:segment)
        }
    }

    private var eventPage: some View {
        @Bindable var model = model
        return VStack(spacing:0) {
            SectionHeading("事件明细") {
                Toggle(L10n.text("包含未归属及失败事件"),isOn:$model.query.includeDiagnostics).toggleStyle(.switch).controlSize(.small)
            }.padding(.horizontal,InstrumentDesign.Spacing.page)
                .padding(.vertical,InstrumentDesign.Spacing.section)
            DisclosureGroup {
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        ForEach(model.quality) { item in
                            HStack(alignment:.top) {
                                if ["failed","unknownBytes","unknownProcess","unknownPath","unknownDevice","excludedSpecial","format"].contains(item.reason) {
                                    Button { model.showQuality(item.reason) } label: { Text(qualityText(item.reason)).frame(maxWidth:.infinity,alignment:.leading) }.buttonStyle(.link)
                                } else { Text(qualityText(item.reason)).frame(maxWidth:.infinity,alignment:.leading) }
                                Text(L10n.number(Int(item.count))).monospacedDigit()
                                Text(L10n.date(item.first,date:.omitted,time:.standard) + " – " + L10n.date(item.last,date:.omitted,time:.standard)).foregroundStyle(.secondary)
                            }.font(.caption)
                        }
                        Text(L10n.text("数据质量计数覆盖整个会话；点击可定位的类别查看事件证据。"))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(L10n.text("未归属的系统级记录可能来自其他磁盘；不会计入目标排名。传输缺口无法推算目标丢失字节。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxHeight:160)
            } label: {
                Label(L10n.text("数据质量与已知限制"),systemImage:hasQualityWarning ? "exclamationmark.shield" : "checkmark.shield")
            }.padding(.horizontal,InstrumentDesign.Spacing.page).padding(.bottom,12)
            Divider()
            Table(model.events,selection:$model.selectedEvent) {
                TableColumn(L10n.text("时间")) { event in Text(L10n.date(event.timestamp,date:.omitted,time:.standard)).monospacedDigit() }.width(95)
                TableColumn(L10n.text("进程")) { event in Text(event.process.name.isEmpty ? L10n.text("未知") : event.process.name).help(event.process.id) }.width(min:110,ideal:145)
                TableColumn(L10n.text("操作"),value:\.operation).width(85)
                TableColumn(L10n.text("字节")) { event in Text(event.bytes.map(ByteRateFormatter.bytes) ?? L10n.text("未知")) }.width(85)
                TableColumn(L10n.text("路径与设备")) { event in
                    VStack(alignment:.leading,spacing:2) {
                        Text(event.path ?? L10n.text("路径未知")).lineLimit(1).truncationMode(.middle)
                        if let device = event.device { Text(device).font(.caption).foregroundStyle(.secondary) }
                    }.help(event.path ?? "").contextMenu {
                        if let path = event.path { Button(L10n.text("复制路径")) { copy(path) } }
                    }
                }
                TableColumn(L10n.text("归属")) { event in Text(event.succeeded ? qualityText(event.attribution) : L10n.text("失败调用"))
                    .help(event.succeeded ? qualityText(event.attribution) : L10n.text("失败调用")) }.width(100)
            }
            .scrollContentBackground(.hidden)
            .onHover { model.hovered = $0 }
            .onKeyPress(phases:.down) { _ in pauseKeyboardUpdates();return .ignored }
            .contextMenu {
                if let event = model.events.first(where:{ $0.id == model.selectedEvent }), let path = event.path {
                    Button(L10n.text("复制路径")) { copy(path) }
                    Button(L10n.text("在 Finder 中显示")) { reveal(path) }
                }
            }
            .overlay {
                if model.loading { eventSkeleton }
                else if model.events.isEmpty { emptyState }
            }
            Divider()
            pager(count:model.events.count)
        }
    }
    private var eventSkeleton: some View {
        VStack(spacing:0) {
            ForEach(0..<12,id:\.self) { _ in
                HStack(spacing:16) {
                    RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(width:80,height:12)
                    RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(width:120,height:12)
                    RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(width:70,height:12)
                    RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(width:70,height:12)
                    RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(height:12)
                    RoundedRectangle(cornerRadius:3).fill(.quaternary).frame(width:85,height:12)
                }.padding(.horizontal,12).frame(height:36)
                Divider()
            }
            Spacer()
        }.background(InstrumentDesign.Palette.canvasRaised).accessibilityHidden(true)
    }
    private var detail: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:InstrumentDesign.Spacing.section) {
                SectionHeading("关联分析") {
                    Button { model.selected = nil } label: { Image(systemName:"xmark") }
                        .buttonStyle(AppIconButtonStyle(size:30))
                        .help(L10n.text("关闭详情")).accessibilityLabel(L10n.text("关闭详情"))
                }
                if let selected = model.selected {
                    Text(selected.name).font(.callout.weight(.semibold)).textSelection(.enabled)
                    Text(L10n.date(selected.first,date:.omitted,time:.standard) + " – " + L10n.date(selected.last,date:.omitted,time:.standard))
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        metric("读取",value:ByteRateFormatter.bytes(model.detailLoading ? selected.readBytes : model.detailTotals.readBytes),symbol:"arrow.down",color:InstrumentDesign.ColorRole.diskRead)
                        Spacer()
                        metric("写入",value:ByteRateFormatter.bytes(model.detailLoading ? selected.writeBytes : model.detailTotals.writeBytes),symbol:"arrow.up",color:InstrumentDesign.ColorRole.diskWrite)
                    }
                    chart(model.detailPoints).frame(height:100)
                        .overlay { if model.detailLoading { ProgressView().controlSize(.small) } }
                    if model.page == .directories {
                        Text(L10n.format("直接读取 %@ · 直接写入 %@",ByteRateFormatter.bytes(selected.directReadBytes),ByteRateFormatter.bytes(selected.directWriteBytes)))
                            .font(.caption.monospacedDigit())
                        Text(L10n.text("当前目录显示包含子目录的量；直接访问量见“仅直接访问”排名。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if model.dimension == .application {
                        Button(L10n.text("应用成员进程")) {
                            model.filter(selected,dimension:.application,destination:.processes)
                        }.buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
                    }
                    detailLinks("相关进程",rows:model.detailProcesses,dimension:.process,destination:.files)
                    detailLinks("相关目录",rows:model.detailDirectories,dimension:.directory,destination:.files)
                    detailLinks("相关文件",rows:model.detailFiles,dimension:.file,destination:.events)
                    Button(L10n.text("查看关联事件"),action:model.showSelectedEvents)
                        .buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
                    if model.page == .directories || model.page == .files {
                        HStack {
                            Button(L10n.text("复制路径")) { copy(selected.id) }
                            Button(L10n.text("在 Finder 中显示")) { reveal(selected.id) }
                        }.buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
                    }
                }
            }.padding(InstrumentDesign.Spacing.section)
        }
    }
    private func detailLinks(_ key:String,rows:[DiskTraceRank],dimension:DiskTraceQuery.Dimension,destination:DiskTracePage) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Text(L10n.text(key)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(rows) { row in
                Button {
                    model.drill(row,dimension:dimension,destination:destination)
                } label: {
                    HStack {
                        Text(row.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength:4)
                        Text(ByteRateFormatter.bytes(row.totalBytes)).monospacedDigit()
                    }.font(.caption)
                }.buttonStyle(.plain).help(row.name)
            }
        }
    }
    private var emptyState: some View {
        VStack(spacing:8) {
            if session.state == "failed" {
                Image(systemName:"exclamationmark.triangle").font(.title).foregroundStyle(InstrumentDesign.ColorRole.warning)
                Text(session.localizedState).font(.callout)
                if let issue = session.issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
            } else {
                Image(systemName:session.isActive ? "waveform.path" : "tray").font(.title).foregroundStyle(.secondary)
                Text(L10n.text(session.isActive ? "等待匹配的磁盘活动" : "此筛选范围内没有已观测活动")).font(.callout)
                Text(L10n.text("未观察到事件不等于磁盘没有 I/O；请检查数据质量或调整筛选。"))
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }.padding(28).frame(maxWidth:.infinity)
    }
    private var footer: some View {
        HStack(spacing:12) {
            Button { model.page = .events } label: {
                Label(qualityStatus,systemImage:hasQualityWarning ? "exclamationmark.triangle" : (session.isActive ? "waveform.path" : "checkmark.shield"))
                    .lineLimit(1)
            }.buttonStyle(.plain)
                .foregroundStyle(hasQualityWarning ? InstrumentDesign.ColorRole.warning : Color.secondary)
            Text(L10n.duration(seconds:session.elapsed)).monospacedDigit()
            Spacer()
            if exportBusy { ProgressView().controlSize(.small) }
            if model.loading { Text(L10n.text("正在分析已接收的数据")).accessibilityAddTraits(.updatesFrequently) }
            if model.hasUpdate {
                Button(L10n.text("有更新 · 刷新排名")) { model.refresh(repository:session.repository,force:true) }
                    .buttonStyle(AppActionButtonStyle(kind:.secondary,size:.compact))
            }
            if session.isActive {
                Text(L10n.text("关闭此窗口会结束采集；本次报告仍可重开。")).lineLimit(1)
            }
        }.font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal,InstrumentDesign.Spacing.page).padding(.vertical,InstrumentDesign.Spacing.related)
    }
    private var qualityStatus: String {
        if session.state == "failed" { return session.localizedState }
        if session.isActive && model.totals.events == 0 { return session.localizedState }
        return L10n.text(model.quality.isEmpty ? "尚未发现采集缺口" : "存在需查看的数据质量信息")
    }
    private var hasQualityWarning: Bool {
        session.state == "failed" || session.issue != nil || !model.quality.isEmpty
    }
    private func moveSelection(_ delta:Int) {
        let rows = model.visibleRows.map(\.0)
        guard !rows.isEmpty else { return }
        pauseKeyboardUpdates()
        let index = rows.firstIndex { $0.id == model.selected?.id } ?? -1
        model.select(rows[min(rows.count-1,max(0,index+delta))])
    }
    private func pauseKeyboardUpdates() {
        model.keyboardInteracting = true;keyboardReset?.cancel()
        keyboardReset = Task { try? await Task.sleep(for:.seconds(2));if !Task.isCancelled { model.keyboardInteracting = false } }
    }
    private func copy(_ value:String) { NSPasteboard.general.clearContents();NSPasteboard.general.setString(value,forType:.string) }
    private func reveal(_ path:String) {
        Task {
            let failure = await Task.detached { () -> Int32? in
                var info = stat()
                return lstat(path,&info) == 0 ? nil : errno
            }.value
            if failure == nil { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:path)]) }
            else if failure == EACCES || failure == EPERM { exportError = L10n.text("无权访问此路径") }
            else if failure == ENOENT { exportError = L10n.text("该路径已删除") }
            else { exportError = L10n.text("该路径已删除或当前无法访问") }
        }
    }
    private func performExport(_ format:DiskTraceExportFormat) {
        guard let repository = session.repository,let report = session.report else { return }
        exportBusy = true
        let query = model.query;let fullPaths = exportsFullPaths;let savedRevision = session.revision
        Task {
            defer { exportBusy = false }
            do {
                if try await DiskTraceExporter.save(repository:repository,report:report,query:query,format:format,fullPaths:fullPaths,currentReport:{ session.report }) {
                    if format == .report { session.markSaved(revision:savedRevision) }
                }
            } catch { exportError = L10n.text("无法保存或导出报告，请检查目标位置和可用空间") }
        }
    }
}

func qualityText(_ reason:String,language:AppLanguage = L10n.effectiveLanguage) -> String {
    switch reason {
    case "target": L10n.text("已确认目标",language:language)
    case "unknownDevice": L10n.text("设备未确认 · 不计入目标",language:language)
    case "unknownPath": L10n.text("路径未知 · 不计入目标",language:language)
    case "unknownProcess": L10n.text("进程身份未确认",language:language)
    case "unknownBytes": L10n.text("字节量未知",language:language)
    case "excludedSpecial": L10n.text("特殊设备 · 已排除",language:language)
    case "excludedOperation": L10n.text("非分析系统调用 · 已排除",language:language)
    case "transport": L10n.text("系统级传输缺口",language:language)
    case "format": L10n.text("无法解析的事件",language:language)
    case "failed": L10n.text("失败调用",language:language)
    case "targetDisconnected": L10n.text("目标已卸载或断开",language:language)
    case "tailFailure": L10n.text("尾部接收未确认",language:language)
    case "descriptorPermission": L10n.text("部分文件描述符受权限限制",language:language)
    case "descriptorBudget": L10n.text("文件描述符基线分批获取，部分路径可能未知",language:language)
    case "mountChanged": L10n.text("追踪期间挂载关系发生变化",language:language)
    case "helperFailure": L10n.text("系统追踪异常结束",language:language)
    default: L10n.text("采集或存储中断",language:language)
    }
}

private struct DiskTraceWindowRegistration: NSViewRepresentable {
    let session: DiskTraceSession
    func makeNSView(context:Context) -> RegistrationView { RegistrationView(session:session) }
    func updateNSView(_ view:RegistrationView,context:Context) { view.session = session; view.register() }
    final class RegistrationView: NSView {
        var session: DiskTraceSession
        private weak var registeredWindow: NSWindow?
        init(session:DiskTraceSession) { self.session = session; super.init(frame:.zero) }
        @available(*,unavailable) required init?(coder:NSCoder) { fatalError() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); register() }
        func register() {
            guard let window, registeredWindow !== window else { return }
            NotificationCenter.default.removeObserver(self)
            registeredWindow = window
            NotificationCenter.default.addObserver(self,selector:#selector(closing),name:NSWindow.willCloseNotification,object:window)
        }
        @objc private func closing() { session.requestStop(reason:"windowClosed") }
        deinit { NotificationCenter.default.removeObserver(self) }
    }
}
