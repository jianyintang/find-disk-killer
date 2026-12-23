import Foundation
import FindDiskKillerCore
import Observation

enum DiskTracePage: String, CaseIterable, Identifiable {
    case overview = "追踪概览"
    case directories = "目录分析"
    case processes = "进程与应用"
    case files = "热点文件"
    case timeline = "时间分析"
    case events = "事件与数据质量"
    var id: String { rawValue }
    var title: String { L10n.text(rawValue) }
    var symbol: String {
        switch self {
        case .overview: "chart.bar.xaxis"
        case .directories: "folder"
        case .processes: "app.connected.to.app.below.fill"
        case .files: "doc.text.magnifyingglass"
        case .timeline: "waveform.path"
        case .events: "list.bullet.rectangle"
        }
    }
}

@MainActor @Observable
final class DiskTraceReportModel {
    var page: DiskTracePage = .overview { didSet { invalidateRows() } }
    var query = DiskTraceQuery()
    var applicationGrouping = false
    var flatDirectories = false { didSet { invalidateRows() } }
    var expanded: Set<String> = [] { didSet { invalidateRows() } }
    var directoryPages: [String:Int] = [:] { didSet { invalidateRows() } }
    var selected: DiskTraceRank?
    var selectedEvent: Int64?
    var hovered = false
    var keyboardInteracting = false
    var loading = true
    var detailLoading = false
    var filterNames: [String:String] = [:]
    var hasUpdate = false
    var error: String?
    private(set) var totals = DiskTraceTotals()
    private(set) var rankedTotals = DiskTraceTotals()
    private(set) var points: [DiskTracePoint] = []
    private(set) var devicePoints: [DiskTracePoint] = []
    private(set) var rows: [DiskTraceRank] = [] { didSet { invalidateRows() } }
    private(set) var events: [DiskTraceEvent] = []
    private(set) var quality: [DiskTraceQuality] = []
    private(set) var directoryChildren: [String:[DiskTraceRank]] = [:] { didSet { invalidateRows() } }
    private(set) var topReadDirectories: [DiskTraceRank] = []
    private(set) var topWriteDirectories: [DiskTraceRank] = []
    private(set) var topReadProcesses: [DiskTraceRank] = []
    private(set) var topWriteProcesses: [DiskTraceRank] = []
    private(set) var detailProcesses: [DiskTraceRank] = []
    private(set) var detailDirectories: [DiskTraceRank] = []
    private(set) var detailFiles: [DiskTraceRank] = []
    private(set) var detailPoints: [DiskTracePoint] = []
    private(set) var detailTotals = DiskTraceTotals()
    @ObservationIgnored private var task: Task<Void,Never>?
    @ObservationIgnored private var detailTask: Task<Void,Never>?
    @ObservationIgnored private var metricTask: Task<Void,Never>?
    @ObservationIgnored private var searchTask: Task<Void,Never>?
    @ObservationIgnored private var history: [(DiskTracePage,DiskTraceQuery)] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var repository: DiskTraceRepository?
    @ObservationIgnored private var presentation: String?

    var dimension: DiskTraceQuery.Dimension {
        switch page {
        case .directories: .directory
        case .processes: applicationGrouping ? .application : .process
        default: .file
        }
    }
    @ObservationIgnored private var cachedRows: [(DiskTraceRank,Int,[String])]?
    private var rowRevision = 0
    private func invalidateRows() {
        cachedRows = nil
        rowRevision &+= 1
    }
    var visibleRows: [(DiskTraceRank,Int,[String])] {
        _ = rowRevision
        if let cachedRows { return cachedRows }
        let result = projectRows()
        cachedRows = result
        return result
    }
    private func projectRows() -> [(DiskTraceRank,Int,[String])] {
        guard page == .directories && !flatDirectories else { return rows.map { ($0,0,[]) } }
        var result: [(DiskTraceRank,Int,[String])] = []
        func append(_ items: [DiskTraceRank], depth: Int) {
            for item in items {
                result.append((item,depth,[]))
                if expanded.contains(item.id) {
                    let children = directoryChildren[item.id] ?? []
                    append(children,depth:depth+1)
                    if (directoryPages[item.id] ?? 0) > 0 || children.count == 100 {
                        result[result.count-1].2.append(item.id)
                    }
                }
            }
        }
        append(rows,depth:0)
        return result
    }
    var canGoBack: Bool { !history.isEmpty }
    var hasFilters: Bool { query.start != nil || query.end != nil || query.direction != nil || query.processID != nil || query.applicationID != nil || query.directory != nil || query.file != nil || !query.search.isEmpty || query.diagnosticReason != nil }

    func queryChanged(repository: DiskTraceRepository?, previous: DiskTraceQuery) {
        searchTask?.cancel()
        if previous.search != query.search {
            query.page = 0
            searchTask = Task { [weak self] in
                try? await Task.sleep(for:.milliseconds(250))
                guard !Task.isCancelled else { return }
                self?.refresh(repository:repository,force:true)
            }
        } else { refresh(repository:repository,force:true) }
    }

    func refreshMetrics(repository: DiskTraceRepository?) {
        guard let repository else { return }
        metricTask?.cancel()
        guard query.layer != "all" else { totals = DiskTraceTotals();return }
        var q = query; q.includeDiagnostics = false
        let original = query
        metricTask = Task { [weak self] in
            guard let totals = try? await repository.totals(q), !Task.isCancelled,
                  self?.query == original else { return }
            self?.totals = totals
        }
    }

    func refresh(repository: DiskTraceRepository?, force: Bool = false) {
        guard let repository else { return }
        self.repository = repository
        let nextPresentation = page.id+":"+dimension.rawValue+":"+String(flatDirectories)
        if presentation != nextPresentation {
            presentation = nextPresentation; rows = []; events = []; directoryChildren = [:]
            loading = true
        }
        if !force && (hovered || keyboardInteracting || Date().timeIntervalSince(lastRefresh) < 1) { hasUpdate = true; return }
        generation += 1
        let generation = generation
        task?.cancel()
        let query = query; let page = page; let dimension = dimension
        let flat = flatDirectories; let expanded = expanded; let pages = directoryPages
        loading = loading || (rows.isEmpty && events.isEmpty && totals.events == 0)
        task = Task { [weak self] in
            // A navigation action and its SwiftUI observer may request the same page.
            await Task.yield()
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            do {
                var request = DiskTraceAnalysisRequest(query:query)
                if [.directories,.processes,.files].contains(page) {
                    request.dimension = dimension
                    request.parent = page == .directories && !flat ? "" : nil
                    request.direct = flat && page == .directories
                    if page == .directories && !flat {
                        request.children = Dictionary(uniqueKeysWithValues:expanded.map { ($0,pages[$0] ?? 0) })
                    }
                }
                request.includeEvents = page == .events
                request.includeOverview = page == .overview || page == .timeline
                request.includeDevice = page == .timeline
                let result = try await repository.analysis(request)
                guard !Task.isCancelled, self.generation == generation else { return }
                self.totals = result.totals; self.rankedTotals = result.totals
                self.points = result.points; self.quality = result.quality; self.devicePoints = result.devicePoints
                self.rows = result.rows; self.events = result.events; self.directoryChildren = result.children
                self.topReadDirectories = result.readDirectories; self.topWriteDirectories = result.writeDirectories
                self.topReadProcesses = result.readProcesses; self.topWriteProcesses = result.writeProcesses
                self.loading = false; self.hasUpdate = false; self.lastRefresh = Date(); self.error = nil
            } catch is CancellationError {} catch {
                guard self.generation == generation else { return }
                self.loading = false; self.error = L10n.text("无法读取分析结果，请重试")
            }
        }
    }

    func filter(_ item: DiskTraceRank, dimension: DiskTraceQuery.Dimension, destination: DiskTracePage) {
        history.append((page,query))
        clearDiagnosticsForAnalysis()
        filterNames[item.id] = item.name
        if dimension == .application { applicationGrouping = false }
        switch dimension {
        case .directory: query.directory = item.id
        case .process: query.processID = item.id
        case .application: query.applicationID = item.id
        case .file: query.file = item.id
        }
        query.page = 0; page = destination; selected = nil
        refresh(repository:repository,force:true)
    }
    func back() {
        guard let value = history.popLast() else { return }
        page = value.0; query = value.1; selected = nil
        refresh(repository:repository,force:true)
    }
    func reset() {
        query = DiskTraceQuery(); history.removeAll(); selected = nil
        refresh(repository:repository,force:true)
    }
    func selectTime(start: Date,end: Date) {
        history.append((page,query))
        query.start = min(start,end); query.end = max(start,end); query.page = 0
        refresh(repository:repository,force:true)
    }
    func toggle(_ row: DiskTraceRank) {
        if expanded.contains(row.id) { expanded.remove(row.id) }
        else { expanded.insert(row.id) }
        refresh(repository:repository,force:true)
    }
    func select(_ row: DiskTraceRank) {
        selected = row; detailTask?.cancel(); detailLoading = true
        detailProcesses = []; detailDirectories = []; detailFiles = []; detailPoints = []
        guard let repository else { return }
        var q = query
        switch dimension {
        case .directory: q.directory = row.id
        case .process: q.processID = row.id
        case .application: q.applicationID = row.id
        case .file: q.file = row.id
        }
        q.page = 0; q.pageSize = 10
        detailTask = Task { [weak self] in
            do {
                var request = DiskTraceAnalysisRequest(query:q); request.includeDetails = true
                let result = try await repository.analysis(request)
                guard !Task.isCancelled, self?.selected?.id == row.id else { return }
                self?.detailLoading = false
                self?.detailTotals = result.totals; self?.detailProcesses = result.detailProcesses
                self?.detailDirectories = result.detailDirectories; self?.detailFiles = result.detailFiles; self?.detailPoints = result.points
            } catch { if !Task.isCancelled { self?.detailLoading = false } }
        }
    }
    func showQuality(_ reason:String) {
        history.append((page,query))
        query = DiskTraceQuery()
        query.includeDiagnostics = true; query.diagnosticReason = reason
        query.layer = "all"; query.page = 0; page = .events
        refresh(repository:repository,force:true)
    }
    func clearDiagnosticsForAnalysis() {
        if query.layer == "all" { query.layer = "request" }
        query.includeDiagnostics = false; query.diagnosticReason = nil
    }
    func selectedQuery() -> DiskTraceQuery {
        var q = query
        guard let selected else { return q }
        switch dimension {
        case .directory: q.directory = selected.id
        case .process: q.processID = selected.id
        case .application: q.applicationID = selected.id
        case .file: q.file = selected.id
        }
        return q
    }
    func drill(_ row: DiskTraceRank, dimension: DiskTraceQuery.Dimension, destination: DiskTracePage) {
        let previous = (page,query)
        query = selectedQuery()
        filter(row,dimension:dimension,destination:destination)
        _ = history.popLast()
        history.append(previous)
    }
    func showSelectedEvents() {
        guard selected != nil else { return }
        history.append((page,query)); query = selectedQuery(); query.page = 0
        page = .events; selected = nil; refresh(repository:repository,force:true)
    }
}

extension DiskTraceSession {
    var localizedState: String {
        switch state {
        case "preparing": L10n.text("正在准备追踪")
        case "starting": L10n.text("正在启动追踪")
        case "approval": L10n.text("等待系统授权")
        case "repairing": L10n.text("正在更新追踪组件")
        case "running": L10n.text("正在采集")
        case "stopping": L10n.text("停止采集")
        case "draining": L10n.text("接收剩余数据")
        case "finalizing": L10n.text("整理报告")
        case "stopUnconfirmed": L10n.text("正在确认追踪已结束")
        case "snapshot": L10n.text("已保存的时间点快照")
        case "failed": L10n.text("追踪未能完成")
        default: L10n.text("报告已完成")
        }
    }
}
