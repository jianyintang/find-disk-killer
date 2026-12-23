import AppKit
import SwiftUI
import FindDiskKillerCore

enum StorageSourceOrder: CaseIterable {
    case defaultOrder, size, growth, cleanup, date
    var title: String {
        switch self {
        case .defaultOrder: L10n.text("默认")
        case .size: L10n.text("已分析空间")
        case .growth: L10n.text("占用变化")
        case .cleanup: L10n.text("可清理项目占用")
        case .date: L10n.text("最近更新")
        }
    }
}

enum StorageInspectorTab: String, CaseIterable, Identifiable {
    case scope, directories, changes, projects
    var id: String { rawValue }
    var title: String {
        switch self {
        case .scope: L10n.text("分析范围")
        case .directories: L10n.text("目录探索")
        case .changes: L10n.text("占用变化")
        case .projects: L10n.text("AI 项目")
        }
    }
}

struct StorageChangeLabel: View {
    let bytes: Int64
    var body: some View {
        Text((bytes > 0 ? "+" : bytes < 0 ? "−" : "") + AgentStorageSizeFormatter.string(bytes.magnitude))
            .monospacedDigit().font(.caption.weight(.medium))
            .foregroundStyle(bytes > 0 ? InstrumentInk.caution : bytes < 0 ? InstrumentInk.positive : InstrumentInk.secondary)
    }
}

struct StorageInspector: View {
    let model: StorageMapModel
    let agents: AgentStorageModel
    @State var tab: StorageInspectorTab
    @Binding var period: StoragePeriod
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AgentStoragePreferences.hidePrivateDetailsKey) private var hidesPrivateDetails = false
    @State private var invalidFolder = false
    @State private var offline: Set<String> = []
    @State private var root: URL?
    @State private var projects: [AgentProject] = []
    @State private var selectedProvider: AgentStorageProvider = .codex

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker(L10n.text("空间地图"), selection: $tab) {
                    ForEach(StorageInspectorTab.allCases) { tab in Text(tab.title).tag(tab) }
                }.labelsHidden().pickerStyle(.segmented)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction).help(L10n.text("关闭"))
            }
            switch tab {
            case .scope: scope
            case .directories:
                if hidesPrivateDetails { privacyNotice } else { DirectoryExplorer(root: $root) }
            case .changes: changes
            case .projects:
                if hidesPrivateDetails { privacyNotice } else { agentProjects.task { agents.enterFeature() } }
            }
        }.padding(20).frame(width: 650, height: 490).background(InstrumentDesign.Palette.canvas)
    }

    private var privacyNotice: some View {
        ContentUnavailableView(L10n.text("录屏保护"), systemImage: "eye.slash",
                               description: Text(L10n.text("隐藏聊天标题和完整路径")))
    }

    private var scope: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { chooseFolder() } label: { Label(L10n.text("添加目录"), systemImage: "folder.badge.plus") }
                    .disabled(model.isWorking || hidesPrivateDetails)
                if !hidesPrivateDetails {
                    Menu(L10n.text("磁盘卷")) {
                        ForEach(model.snapshot?.volumes ?? model.explorer.initialVolumes) { volume in
                            Button(volume.name) { chooseFolder(at: URL(fileURLWithPath: volume.mountPath, isDirectory: true)) }
                        }
                    }.fixedSize().disabled(model.isWorking)
                }
                let invalid = L10n.text("请选择可访问的本地子目录")
                StatusNotice(messages: invalidFolder ? [invalid] : [], summary: invalid)
                Button(L10n.text("完整重新分析")) {
                    Task { await model.verifyAll(including: agents) }
                    dismiss()
                }.disabled(model.isWorking || agents.isScanning)
            }
            Text(L10n.text("自选目录仅用于分析，并限定 Git 搜索范围。移除不会删除文件。"))
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if hidesPrivateDetails {
                        Label(L10n.text("隐藏聊天标题和完整路径"), systemImage: "eye.slash")
                            .foregroundStyle(.secondary).padding(.vertical, 8)
                    }
                    ForEach(hidesPrivateDetails ? [] : model.folders) { folder in
                        HStack {
                            InstrumentGlyph.folder.label(folder.path).lineLimit(1).truncationMode(.middle).help(folder.path)
                            if offline.contains(folder.path) { Text(L10n.text("离线或位置已变化")).foregroundStyle(.orange) }
                            Spacer()
                            Button { model.updateFolders(model.folders.filter { $0 != folder }) } label: { Image(systemName: "minus.circle") }
                                .help(L10n.text("移除")).buttonStyle(.plain).disabled(model.isWorking)
                        }.padding(.vertical, 10)
                        Divider()
                    }
                    if !hidesPrivateDetails {
                        ForEach(model.explorer.reports, id: \.root) { report in
                            HStack {
                                InstrumentGlyph.folder.icon(17).foregroundStyle(InstrumentInk.accent).frame(width: 22)
                                Text(report.root).lineLimit(1).truncationMode(.middle).help(report.root)
                                Spacer()
                                if report.skipped > 0 {
                                    Text(L10n.format("已跳过 %@ 项", L10n.number(report.skipped))).foregroundStyle(.orange)
                                }
                                Text(AgentStorageSizeFormatter.string(report.bytes)).monospacedDigit()
                                StorageFinderButton(path: report.root)
                            }.frame(height: 37)
                            Divider()
                        }
                    }
                    ForEach(StorageSourceCatalog.descriptors) { descriptor in
                        let candidate = model.candidates.first { $0.id == descriptor.id }
                        let result = model.snapshot?.result(for: descriptor.id)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                StorageSourceBrandIcon(sourceID: descriptor.id, fallbackSymbol: descriptor.symbol, size: 22)
                                Text(L10n.text(descriptor.title)).fontWeight(.medium)
                                Spacer()
                                if descriptor.id == .workspace && result == nil {
                                    Button(L10n.text("开始分析")) { model.startAnalysis(sourceID: .workspace); dismiss() }
                                        .disabled(model.isWorking || model.isAnalyzingSource(.workspace))
                                } else {
                                    Text(candidate == nil ? L10n.text("未检测到") : result == nil ? L10n.text("等待分析") :
                                            result?.isComplete == true ? L10n.text("结果完整") : L10n.text("需要核对"))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let result, result.isComplete || result.entryCount > 0 {
                                HStack {
                                    Text(L10n.format("分配 %@ · 逻辑 %@", AgentStorageSizeFormatter.string(result.allocatedBytes),
                                                     AgentStorageSizeFormatter.string(result.logicalBytes)))
                                    if result.skippedEntryCount > 0 {
                                        Text(L10n.format("已跳过 %@ 项", String(result.skippedEntryCount))).foregroundStyle(.orange)
                                    }
                                }.font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
                            }
                            ForEach(hidesPrivateDetails ? [] : (candidate?.roots ?? [])) { item in
                                HStack {
                                    Text(item.path).textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(item.path)
                                        .font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    if item.kind == .directory {
                                        Button { root = URL(fileURLWithPath: item.path).resolvingSymlinksInPath(); tab = .directories }
                                        label: { InstrumentGlyph.folder.icon(16) }.help(L10n.text("目录探索")).accessibilityLabel(L10n.text("目录探索"))
                                    }
                                    StorageFinderButton(path: item.path)
                                }.padding(.leading, 28).buttonStyle(.borderless)
                            }
                        }.padding(.vertical, 10)
                        Divider()
                    }
                }.padding(.horizontal, 12)
            }.instrumentSurface()
        }.task(id: model.folders) {
            let folders = model.folders
            let missing = await Task.detached { Set(folders.filter { $0.validatedURL == nil }.map(\.path)) }.value
            if !Task.isCancelled { offline = missing }
        }
    }

    private func chooseFolder(at location: URL? = nil) {
        pickDirectory(at: location) { url in
            Task {
                guard let folder = await Task.detached(operation: { StorageFolder(url) }).value else {
                    invalidFolder = true
                    return
                }
                invalidFolder = false
                model.updateFolders(model.folders.filter { $0.path != folder.path } + [folder])
            }
        }
    }

    private struct TrendRow: Identifiable {
        let source: StorageSourceResult
        let change: Int64?
        var id: StorageSourceID { source.id }
    }

    private var changesByMagnitude: [TrendRow] {
        guard let snapshot = model.snapshot else { return [] }
        return snapshot.results.map { source in
            let valid = source.isComplete && model.trends.batch == snapshot.id
            return TrendRow(source: source, change: valid ? model.trends.delta(source.id, period: period) : nil)
        }.sorted { lhs, rhs in
            if lhs.change?.magnitude == rhs.change?.magnitude { return lhs.source.allocatedBytes > rhs.source.allocatedBytes }
            guard let left = lhs.change else { return false }
            guard let right = rhs.change else { return true }
            return left.magnitude > right.magnitude
        }
    }

    private var changes: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(L10n.text("对比"), selection: $period) {
                ForEach(StoragePeriod.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
            Text(L10n.text("仅比较相同路径和磁盘卷的完整记录。历史不足时不估算。"))
                .font(.callout).foregroundStyle(.secondary)
            List(changesByMagnitude) { row in
                let source = row.source
                let points = model.trends.history[source.id.rawValue] ?? []
                HStack {
                    StorageSourceBrandIcon(sourceID: source.id, fallbackSymbol: source.descriptor.symbol, size: 20)
                    Text(L10n.text(source.descriptor.title)).lineLimit(1)
                    Spacer()
                    if let point = points.last, source.isComplete, model.trends.batch == model.snapshot?.id {
                        if points.count > 1 { UsageTrace(points: points).frame(width: 80, height: 24) }
                        Text(L10n.date(point.date, date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        if let delta = row.change {
                            StorageChangeLabel(bytes: delta).frame(width: 94, alignment: .trailing)
                        } else { Text(L10n.text("—")).frame(width: 94, alignment: .trailing) }
                    }
                    Text(source.isComplete || source.entryCount > 0 ? AgentStorageSizeFormatter.string(source.allocatedBytes) : L10n.text("—"))
                        .monospacedDigit().frame(width: 105, alignment: .trailing)
                }.padding(.vertical, 7)
            }.listStyle(.inset).clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private var agentProjects: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(L10n.text("来源"), selection: $selectedProvider) {
                ForEach(AgentStorageProvider.conversationProviders) { provider in
                    Text(provider.displayName).tag(provider)
                }
            }.pickerStyle(.segmented)
            Text(L10n.text("按项目汇总可归属的会话数据。共享数据和全局缓存不分摊。"))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Text(selectedProvider.displayName).font(.headline)
                Spacer()
                if agents.isRunningDetail(selectedProvider) {
                    AgentScanBadge(model: agents, provider: selectedProvider)
                    AgentTaskPauseButton(model: agents, provider: selectedProvider)
                    Button(L10n.text("停止分析")) { agents.stopDetail(selectedProvider) }
                } else {
                    Button(L10n.text("开始分析")) { agents.startAnalysis(provider: selectedProvider) }
                }
            }.frame(height: 28)
            if let date = agents.snapshot?.scannedAt {
                Text(L10n.date(date, date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            if projects.isEmpty {
                ContentUnavailableView(L10n.text("暂无数据"), systemImage: "square.stack.3d.up")
            } else {
                List(projects) { item in
                    VStack(spacing: 7) {
                        HStack {
                            Text(item.id).lineLimit(1).truncationMode(.middle).help(item.id)
                            Spacer()
                            Text(L10n.date(item.updated, date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            Text(AgentStorageSizeFormatter.string(item.bytes)).fontWeight(.medium).monospacedDigit()
                        }
                        GeometryReader { proxy in
                            Capsule().fill(InstrumentInk.track).overlay(alignment: .leading) {
                                Capsule().fill(InstrumentInk.meter)
                                    .frame(width: proxy.size.width * Double(item.bytes) / Double(max(1, projects.first?.bytes ?? 1)))
                            }
                        }.frame(height: 5).accessibilityHidden(true)
                    }.padding(.vertical, 6)
                }.listStyle(.inset).clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }.task(id: AgentProject.Key(provider: selectedProvider, date: agents.snapshot?.scannedAt)) {
            projects = []
            let families = agents.snapshot?.families ?? []
            let provider = selectedProvider
            let worker = Task.detached { AgentProject.rank(families, provider: provider) }
            let rows = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled { projects = rows }
        }
    }
}

struct AgentProject: Identifiable, Sendable {
    struct Key: Hashable { let provider: AgentStorageProvider; let date: Date? }
    let id: String
    var bytes: UInt64 = 0
    var updated = Date.distantPast
    static func rank(_ families: [AgentStorageThreadFamily], provider: AgentStorageProvider) -> [Self] {
        var totals: [String: Self] = [:]
        for item in families where item.provider == provider {
            if Task.isCancelled { return [] }
            let path = item.projectPath ?? ""
            let key = path.isEmpty ? L10n.text("未归属") : path
            var row = totals[key] ?? Self(id: key)
            let sum = row.bytes.addingReportingOverflow(item.attributedBytes)
            row.bytes = sum.overflow ? .max : sum.partialValue
            row.updated = max(row.updated, item.updatedAt)
            totals[key] = row
        }
        return totals.values.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
}

@MainActor private func pickDirectory(at location: URL? = nil, _ action: @escaping @MainActor (URL) -> Void) {
    let panel = NSOpenPanel()
    if let location { panel.directoryURL = location }
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.begin { if $0 == .OK, let url = panel.url { action(url) } }
}

@MainActor private func reveal(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
}

private struct DirectoryExplorer: View {
    @Binding var root: URL?
    @State private var trail: [URL] = []
    @State private var result: StorageDirectoryScan?
    @State private var generation = UUID()
    @State private var progress: Int?
    @State private var failure: String?
    @State private var page = 0
    @State private var worker: Task<StorageDirectoryScan, Error>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { root = trail.removeLast() } label: { Image(systemName: "chevron.left") }
                    .disabled(trail.isEmpty).help(L10n.text("返回"))
                Button(L10n.text("选择目录")) {
                    pickDirectory { url in
                        trail = []
                        root = url
                    }
                }
                Text(root?.path ?? "").lineLimit(1).truncationMode(.middle).help(root?.path ?? "")
                Spacer()
                StatusNotice(messages: [failure].compactMap { $0 })
                if let progress {
                    ProgressView().controlSize(.small)
                    Text(L10n.number(progress)).monospacedDigit()
                    Button(L10n.text("停止分析")) { stop() }
                } else if root != nil {
                    Button(L10n.text("重新分析")) { start() }
                }
            }
            if let result {
                HStack {
                    Text(AgentStorageSizeFormatter.string(result.allocated)).font(.title3.bold()).monospacedDigit()
                    if result.skipped > 0 { Text(L10n.format("已跳过 %@ 项", String(result.skipped))).foregroundStyle(.orange) }
                    Spacer()
                    Button { page -= 1 } label: { Image(systemName: "chevron.left") }.disabled(page == 0).help(L10n.text("上一页"))
                    Text(L10n.number(page + 1)).monospacedDigit()
                    Button { page += 1 } label: { Image(systemName: "chevron.right") }
                        .disabled((page + 1) * 100 >= result.rows.count).help(L10n.text("下一页"))
                }
                List(result.rows.dropFirst(page * 100).prefix(100)) { item in
                    HStack {
                        Button {
                            if item.directory, let root { trail.append(root); self.root = item.url }
                            else { reveal(item.id) }
                        } label: {
                            HStack {
                                (item.directory ? InstrumentGlyph.folder : .document).icon(17).foregroundStyle(InstrumentInk.accent)
                                Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                GeometryReader { proxy in
                                    Capsule().fill(InstrumentInk.meter)
                                        .frame(width: proxy.size.width * Double(item.bytes) / Double(max(1, result.rows.first?.bytes ?? 1)))
                                }.frame(width: 80, height: 5)
                                Text(AgentStorageSizeFormatter.string(item.bytes)).monospacedDigit().frame(width: 110, alignment: .trailing)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help(item.id)
                        StorageFinderButton(path: item.id)
                    }.padding(.vertical, 6)
                }.listStyle(.inset).clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ContentUnavailableView(L10n.text("目录探索"), systemImage: "folder", description: Text(L10n.text("按分配空间列出子项，不跟随符号链接或跨越磁盘卷。")))
            }
        }.onChange(of: root, initial: true) { _, _ in result = nil; start() }
            .onDisappear { stop() }
    }

    private func stop() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        progress = nil
    }

    private func start() {
        stop()
        guard let root else { return }
        let token = generation
        failure = nil
        progress = 0
        let update: @Sendable (Int) -> Void = { count in
            Task { @MainActor in if generation == token, progress != nil { progress = count } }
        }
        let task = Task.detached(priority: .utility) { try StorageDirectoryScan.measure(root, progress: update) }
        worker = task
        Task { @MainActor in
            let outcome = await task.result
            guard token == generation else { return }
            switch outcome {
            case .success(let value): result = value; page = 0
            case .failure(let error): failure = L10n.errorDescription(error)
            }
            stop()
        }
    }
}


private struct UsageTrace: View {
    let points: [StorageTrend]
    var body: some View {
        Canvas { context, size in
            guard let last = points.last else { return }
            let samples = points.suffix(120).reversed().prefix { $0.scope == last.scope }.reversed()
            guard samples.count > 1, let first = samples.first,
                  let low = samples.map(\.bytes).min(), let high = samples.map(\.bytes).max(), high > low else { return }
            let duration = last.date.timeIntervalSince(first.date)
            guard duration > 0 else { return }
            var path = Path()
            for (i, sample) in samples.enumerated() {
                let x = size.width * sample.date.timeIntervalSince(first.date) / duration
                let fraction = Double(sample.bytes - low) / Double(high - low)
                let point = CGPoint(x: x, y: 2 + (size.height - 4) * (1 - fraction))
                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .color(.accentColor), lineWidth: 1.6)
        }.accessibilityHidden(true)
    }
}
