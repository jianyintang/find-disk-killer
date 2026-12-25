import AppKit
import FindDiskKillerCore
import SwiftUI

private func displaySize(_ value: UInt64) -> String { AgentStorageSizeFormatter.string(value) }

extension StorageExplorerModel {
    var activity: StorageMapAnalysisActivity? {
        guard running || interrupted else { return nil }
        let title = interrupted ? L10n.text("分析已停止") : L10n.text("目录分析")
        let name = UserDefaults.standard.bool(forKey: AgentStoragePreferences.hidePrivateDetailsKey) ? nil : currentRoot
        return .init(title: title, summary: nil, rows: [.init(id: "folders", title: name ?? title,
                    phaseTitle: title, detail: title, directory: true)], isStopping: false)
    }
}

/// Categories stay in the primary toolbar. These change the view of the same selection.
struct SpaceViewChoices: View {
    @Binding var selection: SpacePerspective
    let width: CGFloat
    @Namespace private var selectionTrack
    @Environment(\.instrumentReduceMotion) private var reduced

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if width >= 735 {
                HStack(spacing: 4) {
                    ForEach(SpacePerspective.allCases, id: \.self) { item in
                        Button {
                            withAnimation(reduced ? nil : .smooth(duration: 0.19)) { selection = item }
                        } label: {
                            Text(item.title).font(.callout.weight(.medium))
                                .foregroundStyle(selection == item ? InstrumentInk.strong : InstrumentInk.secondary)
                                .padding(.horizontal, 10).frame(height: 26)
                                .background {
                                    if selection == item {
                                        RoundedRectangle(cornerRadius: 7).fill(InstrumentInk.selection)
                                            .matchedGeometryEffect(id: "perspective", in: selectionTrack)
                                    }
                                }
                                .contentShape(Rectangle())
                        }.buttonStyle(SpacePressStyle()).accessibilityAddTraits(selection == item ? .isSelected : [])
                            .accessibilityIdentifier("space-view-" + item.rawValue)
                    }
                }.fixedSize()
            }
            Picker(L10n.text("空间地图"), selection: $selection) {
                ForEach(SpacePerspective.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().pickerStyle(.menu).accessibilityIdentifier("space-perspective")
        }.frame(maxWidth: max(125, min(510, width - 325)), alignment: .leading)
    }
}

struct ProjectionInput: Equatable {
    let location: SpaceLocation
    let query: String
    let descending: Bool
    let expanded: Set<String>
    let limit: Int
    let reset: Int
    let revision: Int
    let batch: UUID?
    let sources: [SpaceSourceSummary]
    let cleanupCount: Int
    let privacy: Bool
    var language: AppLanguage = L10n.effectiveLanguage
}

struct StorageExplorerView<Sources: View>: View {
    let model: StorageMapModel
    let volumes: [StorageVolumeSnapshot]
    let width: CGFloat
    let sources: [SpaceSourceSummary]
    let cleanup: StorageSafeCleanupIndex
    let openSource: (StorageSourceID) -> String?
    @ViewBuilder let sourceList: () -> Sources
    @AppStorage(AgentStoragePreferences.hidePrivateDetailsKey) private var privacy = false
    private var projection: SpaceProjection { workspace.lastProjection }
    private var applied: ProjectionInput? { workspace.lastInput }
    @State private var preview: SpacePreview?
    @State private var issue: String?
    @FocusState private var searching: Bool
    @Environment(\.instrumentReduceMotion) private var reduceMotion
    private var explorer: StorageExplorerModel { model.explorer }
    private var workspace: SpaceWorkspace { explorer.workspace }
    private var location: SpaceLocation { workspace.location }
    private var mode: SpacePerspective { location.perspective }
    private var page: SpaceNavigation { workspace.page }
    private var switching: Bool { applied?.location != location || applied?.privacy != privacy || applied?.language != L10n.effectiveLanguage }
    private var sameBatch: Bool { model.snapshot?.id == explorer.batch }
    private var selected: [StorageCleanupRequest] { projection.selected(workspace.selected) }
    private var ready: Bool {
        !model.needsValidation && !model.isWorking && model.reanalyzingSourceIDs.isEmpty && !workspace.executing && !privacy
    }
    private var input: ProjectionInput {
        ProjectionInput(location: location, query: page.query, descending: page.descending, expanded: page.expanded,
                        limit: page.limit, reset: workspace.reset, revision: explorer.revision, batch: model.snapshot?.id,
                        sources: sources, cleanupCount: cleanup.requestOrder.count, privacy: privacy)
    }

    var body: some View {
        @Bindable var workspace = workspace
        VStack(alignment: .leading, spacing: 9) {
            volumeStrip.frame(height: width >= 755 ? 76 : 64)
            let searchWidth = min(170, max(108, width * 0.15))
            let volumeWidth = min(136, max(126, width * 0.16))
            HStack(spacing: 10) {
                StorageSourceScopeControl(scope: Binding(get: { location.scope }, set: { workspace.selectCategory($0) }))
                    .frame(width: min(680, max(120, width - volumeWidth - searchWidth - 30)))
                Spacer(minLength: 0)
                Picker(L10n.text("磁盘卷"), selection: $workspace.location.volume) {
                    Text(L10n.text("所有卷")).tag(String?.none)
                    ForEach(volumes) { Text($0.name).tag(Optional($0.id)) }
                }.labelsHidden().frame(width: volumeWidth)
                    .accessibilityLabel(L10n.text("磁盘卷"))
                HStack(spacing: 5) {
                    InstrumentGlyph.search.icon(15).foregroundStyle(InstrumentInk.secondary)
                    TextField(L10n.text("搜索"), text: $workspace.page.query)
                        .textFieldStyle(.plain).focused($searching).onExitCommand { workspace.page.query = ""; searching = false }
                    if !page.query.isEmpty {
                        Button { workspace.page.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).help(L10n.text("重置"))
                    }
                }.padding(.horizontal, 8).frame(width: searchWidth, height: 28)
                    .background(.primary.opacity(0.048), in: RoundedRectangle(cornerRadius: 8))
                    .background(Button(L10n.text("搜索")) { searching = true }.keyboardShortcut("f").hidden())
            }.frame(height: 32)
            if mode == .sources {
                sourceList().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ScrollViewReader { proxy in
                    VStack(spacing: 0) {
                        summary(proxy).frame(height: 44).padding(.horizontal, 14)
                        Divider()
                        results.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .disabled(switching).accessibilityHidden(switching)
                            .overlay(alignment: .top) {
                                if switching, applied != nil {
                                    DelayedSpaceProgress()
                                }
                            }
                    }.instrumentSurface(elevated: true)
                }
            }
        }
        .task(id: input) { await update(input) }
        .sheet(item: $preview) { value in
            SpaceConfirmation(preview: value, volumes: volumes, privacy: privacy,
                              valid: value.valid(for: model.snapshot?.id, index: cleanup, ready: ready),
                              dismiss: { preview = nil }, confirm: { execute(value) })
        }
        .onChange(of: privacy) { _, _ in preview = nil; issue = nil; workspace.receipt = []; workspace.outcomes = [:] }
    }

    private var volumeStrip: some View {
        HStack(spacing: 12) {
            ForEach(volumes.prefix(width < 1140 ? 2 : 3)) { volume in
                let reports = sameBatch ? explorer.reports.filter { $0.volumeID == volume.id } : []
                SpaceVolume(volume: volume, reports: reports, selected: location.volume == volume.id,
                            compact: width < 755, measured: model.snapshot != nil || model.isPresentingLiveResults,
                            canExpand: ready && sameBatch && !explorer.running && explorer.canExtend,
                            expanded: explorer.expandedVolumes.contains(volume.id), extend: {
                    if let snapshot = model.snapshot { explorer.expand(volume, snapshot: snapshot) }
                }) {
                    workspace.location.volume = location.volume == volume.id ? nil : volume.id
                }
            }
            if volumes.isEmpty {
                RoundedRectangle(cornerRadius: 12).fill(.secondary.opacity(0.06)).accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private func summary(_ proxy: ScrollViewProxy) -> some View {
        @Bindable var workspace = workspace
        HStack(spacing: 10) {
            SpaceViewChoices(selection: $workspace.location.perspective, width: width)
            Divider().frame(height: 16)
            if mode == .cleanup {
                let requests = selected
                let hidden = max(0, workspace.selected.count - requests.count)
                Text(L10n.format("%d 个项目", requests.count) + "  ·  " + displaySize(requests.reduce(0) { $0 + $1.displayBytes }))
                    .monospacedDigit().fontWeight(.medium)
                if hidden > 0 { Text(L10n.format("筛选外已选 %d 项", hidden)).foregroundStyle(.orange) }
                Spacer(minLength: 0)
                if !workspace.receipt.isEmpty && !privacy {
                    StatusNotice(messages: workspace.receipt, summary: L10n.text("处理结果"), showsCount: false,
                                 symbol: "list.bullet.clipboard", tint: .accentColor)
                }
                if workspace.executing { ProgressView().controlSize(.small) }
                Button(L10n.text("预览所选")) { present(requests) }
                    .disabled(requests.isEmpty || !ready || applied != input).accessibilityIdentifier("space-preview")
            } else {
                if width >= 1100 {
                    Text(mode == .files ? "≥ 128 MiB" : L10n.text("当前筛选合计"))
                        .foregroundStyle(.secondary)
                }
                Text(applied == nil || applied?.privacy != privacy || (projection.rows.isEmpty && model.isWorking) ? "—" : displaySize(projection.totalBytes))
                    .monospacedDigit().fontWeight(.semibold).contentTransition(reduceMotion ? .identity : .numericText())
                    .foregroundStyle(InstrumentInk.strong).fixedSize()
                    .accessibilityLabel(L10n.text("当前筛选合计") + " " + displaySize(projection.totalBytes))
                if width >= 990 && issue == nil && !projection.canReorder {
                    SpaceSegments(rows: projection.segments) { row in
                        workspace.page.focus = row.id
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { proxy.scrollTo(row.id, anchor: .top) }
                    }.frame(maxWidth: 180).frame(height: 24).help(L10n.text("占用前五项"))
                }
                Spacer(minLength: 0)
                if let issue { StatusNotice(messages: [issue], summary: L10n.text("需要核对"), showsCount: false, symbol: "info.circle", tint: .orange) }
                if projection.canReorder {
                    Button(L10n.text("更新排序")) { workspace.page.order = []; workspace.reset &+= 1 }
                }
                Button {
                    workspace.page.order = []
                    workspace.page.descending.toggle()
                } label: { Label(L10n.text("已分析空间"), systemImage: page.descending ? "arrow.down" : "arrow.up") }
                    .buttonStyle(.plain).help(L10n.text("排序"))
            }
        }.font(.callout).lineLimit(1).controlSize(.small)
    }

    @ViewBuilder private var results: some View {
        if applied == nil || applied?.privacy != privacy || applied?.language != L10n.effectiveLanguage || projection.rows.isEmpty {
            if applied == nil || applied?.privacy != privacy || applied?.language != L10n.effectiveLanguage || ((model.isWorking || explorer.running) && page.query.isEmpty && mode != .cleanup && !privacy) {
                VStack(spacing: 0) {
                    ForEach(0..<4) { _ in
                        HStack(spacing: 12) {
                            RoundedRectangle(cornerRadius: 8).frame(width: 32, height: 32)
                            VStack(alignment: .leading) { Capsule().frame(width: 115, height: 11); Capsule().frame(width: 170, height: 8) }
                            Spacer()
                            Capsule().frame(width: 72, height: 12)
                        }.padding(.horizontal, 14).frame(height: 62).foregroundStyle(.secondary.opacity(0.1))
                    }
                    Spacer(minLength: 0)
                }.clipped().accessibilityHidden(true)
            } else {
                InstrumentEmptyResult(glyph: privacy ? .shield : .map,
                                      title: privacy ? L10n.text("已隐藏隐私信息") : L10n.text("没有匹配的项目"))
            }
        } else {
            @Bindable var workspace = workspace
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(projection.rows) { row in
                        SpaceResultRow(row: row, width: width, top: projection.topSize,
                                       tint: projection.segments.firstIndex(where: { $0.id == row.id }).map { InstrumentInk.rank($0) } ?? InstrumentInk.mutedMeter,
                                       workspace: workspace, ready: ready && applied == input,
                                       hidden: privacy, action: { activate(row) })
                            .id(row.id)
                            .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: 3)))
                    }
                    if page.limit < projection.count {
                        Button(L10n.text("显示更多")) { workspace.page.limit += 100 }.padding(12)
                    }
                }.scrollTargetLayout()
            }.scrollPosition(id: Binding(get: { switching ? nil : workspace.page.anchor }, set: { id in
                if let id, applied?.location == location {
                    workspace.page.anchor = id
                    if id != projection.rows.first?.id, workspace.page.order.isEmpty, workspace.page.query.isEmpty {
                        workspace.page.order = projection.order
                    }
                }
            }), anchor: .top)
        }
    }


    private func activate(_ row: SpaceRow) {
        workspace.page.focus = row.id
        if let source = row.source { issue = openSource(source) }
        else if let request = row.request { present([request]) }
        else if !row.children.isEmpty {
            if !workspace.page.expanded.insert(row.id).inserted { workspace.page.expanded.remove(row.id) }
        }
    }

    private func update(_ key: ProjectionInput) async {
        let index = cleanup
        workspace.validateSelection(batch: key.batch, index: index)
        if applied?.location != key.location { issue = nil }
        guard key.location.perspective != .sources else { return }
        let reports = explorer.reports + explorer.pending
        let fresh = sameBatch ? Set(explorer.reports.map(\.root)) : []
        let state = page, volumes = volumes, supplemental = explorer.supplementalRoots
        if applied?.location == location && applied?.query != key.query { try? await Task.sleep(for: .milliseconds(90)) }
        guard !Task.isCancelled else { return }
        let worker = Task.detached(priority: .userInitiated) {
            try SpaceProjection.make(location: key.location, page: state, reports: reports, fresh: fresh,
                                     sources: key.sources, cleanup: index, volumes: volumes, privacy: key.privacy, supplementalRoots: supplemental)
        }
        let next = await withTaskCancellationHandler { try? await worker.value } onCancel: { worker.cancel() }
        guard let next, !Task.isCancelled, input == key else { return }
        if let applied, applied.location == key.location, applied.query != key.query {
            if applied.query.isEmpty { workspace.page.unfilteredAnchor = workspace.page.anchor }
            workspace.page.anchor = key.query.isEmpty ? workspace.page.unfilteredAnchor : nil
        }
        if key.query.isEmpty && (workspace.page.focus != nil || !workspace.page.order.isEmpty) {
            workspace.page.order = next.order
        }
        // Keep the last valid rows mounted while a new projection is being prepared.
        // Never animate the scan stream or move hundreds of offscreen rows at once.
        let intentional = applied.map {
            $0.privacy == key.privacy && ($0.location != key.location || $0.expanded != key.expanded
                || $0.descending != key.descending || $0.query != key.query)
        } ?? false
        let bounded = max(projection.rows.count, next.rows.count) <= 120
        withAnimation(intentional && bounded && !reduceMotion ? .smooth(duration: 0.19) : nil) {
            workspace.lastProjection = next
            workspace.lastInput = key
        }
    }

    private func present(_ requests: [StorageCleanupRequest]) {
        guard let batch = model.snapshot?.id, ready, applied == input, !requests.isEmpty else { return }
        preview = SpacePreview(batch: batch, requests: requests)
    }

    private func execute(_ value: SpacePreview) {
        guard !StorageReadScope.isReadOnly, value.valid(for: model.snapshot?.id, index: cleanup, ready: ready) else { return }
        preview = nil
        workspace.executing = true
        workspace.receipt = []
        workspace.resultBatch = value.batch
        Task {
            let executor = StorageResourceCleanupExecutor()
            var updated = Set<StorageSourceID>()
            for request in value.requests {
                guard !Task.isCancelled, model.snapshot?.id == value.batch, !model.needsValidation, !model.isWorking,
                      model.reanalyzingSourceIDs.isEmpty, let source = cleanup.sourceIDByRequestID[request.id] else {
                    workspace.receipt.append(L10n.text("需要核对")); break
                }
                let before = await StorageCapacityReading.read(request.target)
                let summary = await executor.execute([request])
                guard let outcome = summary.outcomes.first else { continue }
                let message = outcome.errorDescription ?? L10n.text("已移到废纸篓")
                workspace.outcomes[request.id] = message
                var line = (request.cachePath ?? request.title) + "  ·  " + displaySize(request.displayBytes) + "  ·  " + message
                if let before, let after = await StorageCapacityReading.read(request.target), before.volume == after.volume {
                    let delta = after.available - before.available
                    line += "  ·  " + L10n.text("卷可用空间变化，含其他磁盘活动") + " " + (delta >= 0 ? "+" : "−") + displaySize(delta.magnitude)
                }
                workspace.receipt.append(line)
                if outcome.succeeded { workspace.selected[request.id] = nil; updated.insert(source) }
            }
            workspace.executing = false
            for source in updated { model.refreshAfterCleanup(sourceID: source) }
        }
    }
}

private struct SpaceSegments: View {
    let rows: [SpaceRow]
    let select: (SpaceRow) -> Void
    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1.5) {
                ForEach(rows.indices, id: \.self) { index in
                    segment(index, width: geo.size.width)
                }
            }
        }
    }

    private func segment(_ index: Int, width: CGFloat) -> some View {
        let row = rows[index]
        let total = rows.reduce(0.0) { $0 + Double($1.bytes) }
        let available = max(0, width - 1.5 * CGFloat(max(0, rows.count - 1)))
        let length: CGFloat = available * CGFloat(Double(row.bytes) / max(total, 1))
        let description = [row.name, row.subtitle, displaySize(row.bytes)].joined(separator: "  ·  ")
        return Button(action: { select(row) }) {
            RoundedRectangle(cornerRadius: 2).fill(InstrumentInk.rank(index)).frame(width: length, height: 8)
                .frame(height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain).help(description).accessibilityLabel(description)
    }
}

private struct DelayedSpaceProgress: View {
    @State private var visible = false
    var body: some View {
        Group {
            if visible {
                ProgressView().controlSize(.small).padding(6).background(.regularMaterial, in: Capsule())
            } else { Color.clear.frame(width: 1, height: 1) }
        }.task {
            try? await Task.sleep(for: .milliseconds(160))
            if !Task.isCancelled { visible = true }
        }
    }
}

private struct SpacePressStyle: ButtonStyle {
    @Environment(\.instrumentReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.66 : 1)
            .scaleEffect(configuration.isPressed && !reduced ? 0.985 : 1)
            .animation(reduced ? nil : .easeOut(duration: 0.11), value: configuration.isPressed)
    }
}

private struct SpaceVolume: View {
    @Environment(\.instrumentReduceMotion) private var reduced
    let volume: StorageVolumeSnapshot
    let reports: [StorageDirectoryReport]
    private var extra: UInt64 { reports.reduce(0) { $0 + $1.bytes } }
    private var excluded: UInt64 { reports.reduce(0) { $0 + ($1.excludedSharedBytes ?? 0) } }
    private var fallback: UInt64 { reports.reduce(0) { $0 + ($1.fallbackAllocationBytes ?? 0) } }
    let selected: Bool
    let compact: Bool
    let measured: Bool
    let canExpand: Bool
    let expanded: Bool
    let extend: () -> Void
    let select: () -> Void
    @State private var details = false
    private var accounted: UInt64 { volume.analyzedBytes + extra }
    private var reliable: Bool { measured && volume.capacityUnknown != true && volume.usedBytes >= accounted && volume.usedBytes > 0 }
    private var fraction: Double { reliable ? Double(accounted) / Double(volume.usedBytes) : 0 }
    var body: some View {
        HStack(spacing: 10) {
            Button(action: select) {
                let color = volume.mountPath == "/" ? InstrumentInk.meter : InstrumentInk.jade
                HStack(spacing: compact ? 7 : 12) {
                    if !compact {
                        (volume.mountPath == "/" ? InstrumentGlyph.drive : .portable).illustration(36)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            Text(volume.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(reliable ? L10n.coverage(fraction) : "—").fontWeight(.semibold)
                                .contentTransition(reduced ? .identity : .numericText()).fixedSize()
                        }.foregroundStyle(InstrumentInk.strong)
                        GeometryReader { proxy in
                            Capsule().fill(InstrumentInk.track).overlay(alignment: .leading) {
                                Capsule().fill(color)
                                    .frame(width: proxy.size.width * fraction)
                                    .animation(reduced ? nil : .smooth(duration: 0.3), value: fraction)
                            }
                        }.frame(height: 4).accessibilityHidden(true)
                        HStack(spacing: 4) {
                            Text(measured ? displaySize(accounted) : "—").fontWeight(.medium)
                            Spacer(minLength: 0)
                            if !compact {
                                Text(L10n.text("未归属") + " " + (reliable ? displaySize(volume.usedBytes - accounted) : "—"))
                            }
                        }.foregroundStyle(InstrumentInk.secondary).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(SpacePressStyle()).accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityLabel([volume.name, reliable ? L10n.coverage(fraction) : "—",
                                     L10n.text("已分析空间") + " " + (measured ? displaySize(accounted) : "—"),
                                     L10n.text("未归属") + " " + (reliable ? displaySize(volume.usedBytes - accounted) : "—")].joined(separator: ", "))
            Button { details = true } label: {
                if reliable || !measured {
                    VStack(spacing: 3) {
                        (expanded || !canExpand ? InstrumentGlyph.information : .addFolder).icon(17)
                    }.fixedSize().frame(minWidth: 30, minHeight: 42).contentShape(Rectangle())
                }
                else { Image(systemName: "exclamationmark.triangle") }
            }
                .buttonStyle(.plain).help(L10n.text(expanded || !canExpand || !reliable ? "查看详情" : "补充分析"))
                .accessibilityLabel(volume.name + " · " + L10n.text(expanded || !canExpand || !reliable ? "查看详情" : "补充分析"))
                .accessibilityIdentifier("volume-details-" + volume.id)
                .foregroundStyle(reliable || !measured ? InstrumentInk.secondary : InstrumentInk.caution)
                .popover(isPresented: $details) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(volume.name).font(.headline)
                        Text(volume.mountPath).font(.caption).textSelection(.enabled)
                        LabeledContent(L10n.text("已分析空间"), value: displaySize(accounted))
                        LabeledContent(L10n.text("已用"), value: volume.capacityUnknown == true ? "—" : displaySize(volume.usedBytes))
                        LabeledContent(L10n.text("可用空间"), value: volume.capacityUnknown == true ? "—" : displaySize(volume.availableCapacity))
                        LabeledContent(L10n.text("未归属"), value: reliable ? displaySize(volume.usedBytes - accounted) : L10n.text("需要核对"))
                        if excluded > 0 {
                            LabeledContent(L10n.text("未计入的共享分配量"), value: displaySize(excluded))
                            Text(L10n.text("新增范围按独占空间估算。共享分配量可能重复，不能相加或视为可清理空间。"))
                                .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
                        }
                        if fallback > 0 {
                            LabeledContent(L10n.text("按文件分配量估算"), value: displaySize(fallback))
                        }
                        Text(L10n.text("统计已识别来源的文件分配空间，不代表整个磁盘的已用空间。"))
                            .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                        if !expanded && reliable {
                            Divider()
                            Text(L10n.text(volume.mountPath == "/" ? "补充检查个人主目录下的其他可见文件夹。" : "补充检查此卷上的可见文件夹和可识别的工具数据。"))
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                            Text(L10n.text("仅本次会话读取本地元数据，不会加入清理列表。"))
                                .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
                            Button { details = false; extend() } label: {
                                InstrumentGlyph.addFolder.label(L10n.text("补充分析"))
                            }.buttonStyle(AppActionButtonStyle(kind: .primary)).disabled(!canExpand)
                                .accessibilityIdentifier("extend-storage-coverage")
                        }
                    }.padding(16).frame(width: 320)
                }
        }.monospacedDigit().padding(.horizontal, compact ? 10 : 14).frame(height: compact ? 64 : 76)
            .background(selected ? InstrumentInk.selection : InstrumentInk.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? InstrumentInk.accent : InstrumentInk.separator, lineWidth: selected ? 1.5 : 1))
            .animation(reduced ? nil : .easeInOut(duration: 0.18), value: selected)
    }
}

enum StorageFinderTarget {
    static func supported(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              !(path as NSString).pathComponents.contains("..") else { return false }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR,
              access(path, R_OK) == 0, access((path as NSString).deletingLastPathComponent, R_OK | X_OK) == 0 else { return false }
        return info.st_mode & S_IFMT != S_IFDIR || access(path, X_OK) == 0
    }
}

/// The slot stays fixed while checking access. A stale snapshot never opens a fallback folder.
struct StorageFinderButton: View {
    let path: String
    var onSelect: () -> Void = {}
    @State private var availablePath: String?
    @State private var phase = Phase.idle
    @State private var operation: Task<Void, Never>?
    @Environment(\.instrumentReduceMotion) private var reduced
    private enum Phase { case idle, opening, sent, failed }
    private var label: String {
        switch phase {
        case .idle: L10n.text("在 Finder 中显示")
        case .opening: L10n.text("正在定位…")
        case .sent: L10n.text("已在 Finder 中定位")
        case .failed: L10n.text("无法定位，请检查文件或访问权限")
        }
    }
    var body: some View {
        ZStack {
            if availablePath == path {
                Button(action: locate) {
                    switch phase {
                    case .idle: InstrumentGlyph.folder.icon(16)
                    case .opening: ProgressView().controlSize(.small)
                    case .sent: Image(systemName: "checkmark.circle.fill").foregroundStyle(InstrumentInk.accent)
                    case .failed: Image(systemName: "exclamationmark.triangle").foregroundStyle(InstrumentInk.caution)
                    }
                }
                .buttonStyle(AppIconButtonStyle(size: 26, isFramed: false, tint: InstrumentInk.secondary))
                .disabled(phase != .idle).help(label).accessibilityLabel(label)
                .accessibilityIdentifier("storage-reveal-in-finder")
            }
        }.frame(width: 26, height: 26)
            .animation(reduced ? nil : .easeOut(duration: 0.13), value: phase)
            .task(id: path) {
                operation?.cancel()
                phase = .idle
                let target = path
                let eligible = await Task.detached(priority: .utility) { StorageFinderTarget.supported(target) }.value
                if !Task.isCancelled { availablePath = eligible ? target : nil }
            }
            .onDisappear { operation?.cancel() }
    }
    private func locate() {
        guard phase == .idle else { return }
        onSelect()
        phase = .opening
        let target = path
        operation = Task { @MainActor in
            let valid = await Task.detached(priority: .userInitiated) { StorageFinderTarget.supported(target) }.value
            guard !Task.isCancelled else { return }
            let sent = valid && NSWorkspace.shared.selectFile(target, inFileViewerRootedAtPath: "")
            phase = sent ? .sent : .failed
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: label, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            try? await Task.sleep(for: .milliseconds(sent ? 1450 : 2400))
            guard !Task.isCancelled else { return }
            if !valid { availablePath = nil }
            phase = .idle
        }
    }
}

private struct SpaceResultRow: View {
    let row: SpaceRow
    let width: CGFloat
    let top: UInt64
    let tint: Color
    let workspace: SpaceWorkspace
    let ready: Bool
    let hidden: Bool
    let action: () -> Void
    @State private var details = false
    @State private var hovered = false
    @Environment(\.instrumentReduceMotion) private var reduceMotion
    private var group: Bool { !row.children.isEmpty }
    private var expanded: Bool { workspace.page.expanded.contains(row.id) }
    private var active: Bool { workspace.page.focus == row.id }
    private var caption: String {
        if row.previous { return L10n.text("当前显示上次核对结果") }
        if let item = row.item, let markers = item.markers, item.coveragePurpose != .testRuns, !hidden {
            return markers.joined(separator: " + ") + "  ·  " + item.path
        }
        if hidden { return row.subtitle }
        if let request = row.request, let result = workspace.outcomes[request.id] { return result }
        return row.path ?? row.subtitle
    }
    private var label: String {
        if group { return expanded ? L10n.text("收起") : L10n.text("查看明细") }
        if row.request != nil { return L10n.text("预览清理") }
        return L10n.text("查看详情")
    }
    private func activate() {
        workspace.page.focus = row.id
        if row.item != nil { details = true } else { action() }
    }
    var body: some View {
        HStack(spacing: 12) {
            if let request = row.request {
                Toggle(row.name, isOn: Binding(get: { workspace.selected[request.id] == request }, set: { value in
                    workspace.selected[request.id] = value ? request : nil
                })).labelsHidden().toggleStyle(.checkbox).disabled(!ready)
            }
            Button(action: activate) {
                HStack(spacing: 12) {
                    if let id = row.source ?? row.artworkID {
                        StorageSourceBrandIcon(sourceID: id, fallbackSymbol: row.symbol, size: 32)
                    } else if let brand = row.brand {
                        ToolBrandIcon(brand: brand, size: 32)
                    } else if let identifier = row.applicationIdentifier {
                        ApplicationDataIcon(identifier: identifier, size: 32)
                    } else {
                        let glyph = row.usage?.glyph ?? row.kind?.glyph ?? .folder
                        glyph.illustration(31).frame(width: 32, height: 32)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.name).fontWeight(row.nested ? .regular : .semibold).truncationMode(.middle)
                        AgentTaskStatus(source: row.source) {
                            Text(caption).font(.caption).foregroundStyle(InstrumentInk.secondary).truncationMode(.middle)
                        }.frame(height: 21, alignment: .leading)
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(SpacePressStyle()).disabled(row.request != nil && !ready).help(caption)
            if width > 800, let item = row.item, item.modified > 0 {
                Text(L10n.date(Date(timeIntervalSince1970: item.modified), date: .abbreviated, time: .omitted))
                    .foregroundStyle(.secondary).font(.caption).lineLimit(1)
            }
            if width > 670 {
                GeometryReader { geo in
                    Capsule().fill(InstrumentInk.track).overlay(alignment: .leading) {
                        Capsule().fill(tint).frame(width: max(0, geo.size.width * min(1, Double(row.bytes) / Double(max(1, top)))))
                    }
                }.frame(width: min(135, width * 0.13), height: 5).accessibilityHidden(true)
            }
            let amount = displaySize(row.bytes).split(separator: " ", maxSplits: 1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(String(amount[0])).monospacedDigit().fontWeight(.semibold).foregroundStyle(InstrumentInk.strong)
                if amount.count > 1 { Text(String(amount[1])).font(.caption.weight(.medium)).foregroundStyle(InstrumentInk.secondary) }
            }.lineLimit(1).minimumScaleFactor(0.8).frame(width: 96, alignment: .trailing)
            if let path = row.path, !hidden {
                StorageFinderButton(path: path) { workspace.page.focus = row.id }
                    .id(path)
            } else if width > 670 {
                Color.clear.frame(width: 26, height: 26).accessibilityHidden(true)
            }
            Button(action: activate) {
                HStack(spacing: 6) {
                    if width > 700 && row.source == nil { Text(label).lineLimit(1).minimumScaleFactor(0.8) }
                    if group || row.source != nil {
                        Image(systemName: "chevron.right").font(.caption.weight(.medium))
                            .rotationEffect(.degrees(group && expanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: expanded)
                    } else {
                        (row.request != nil ? InstrumentGlyph.shield : .information).icon(16)
                    }
                }.font(.callout.weight(.medium))
                    .frame(width: width > 700 ? 115 : 23, height: 28, alignment: .trailing).contentShape(Rectangle())
            }.buttonStyle(SpacePressStyle()).foregroundStyle(hovered || active ? InstrumentInk.accent : InstrumentInk.secondary)
                .help(label).accessibilityLabel(label)
                .disabled(row.request != nil && !ready)
                .popover(isPresented: $details) { if let item = row.item, !hidden { SpaceEvidence(item: item, previous: row.previous) } }
        }.padding(.leading, row.nested ? 42 : 14).padding(.trailing, 16).frame(height: 62)
            .background(active ? InstrumentInk.selection : Color.primary.opacity(hovered ? 0.043 : row.nested ? 0.018 : 0))
            .overlay(alignment: .bottom) { Divider().padding(.leading, row.nested ? 86 : 58).opacity(0.52) }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: active)
            .onHover { hovered = $0 }
    }
}

private struct SpaceEvidence: View {
    let item: StorageDirectoryItem
    let previous: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let usage = SpaceUsage.identify(item, home: StorageReadScope.home.path, supplemental: false)
            usage.glyph.label(usage.title).font(.headline)
            Text(item.path).textSelection(.enabled).font(.callout).foregroundStyle(.secondary)
            if previous { Text(L10n.text("当前显示上次核对结果")).foregroundStyle(.orange) }
            Divider()
            LabeledContent(L10n.text("已分析空间"), value: displaySize(item.bytes))
            LabeledContent(L10n.text("逻辑大小"), value: displaySize(item.logicalBytes))
            LabeledContent(L10n.text("文件系统条目"), value: L10n.number(item.count))
            if let old = item.previousBytes, old != item.bytes {
                LabeledContent(L10n.text("占用变化")) { StorageChangeLabel(bytes: Int64(clamping: item.bytes) - Int64(clamping: old)) }
            }
            if item.modified > 0 {
                LabeledContent(L10n.text("最后修改"), value: L10n.date(Date(timeIntervalSince1970: item.modified), date: .abbreviated, time: .shortened))
            }
            if let markers = item.markers, !markers.isEmpty {
                LabeledContent(L10n.text("识别依据"), value: markers.joined(separator: " + "))
                    .font(.callout).textSelection(.enabled)
            }
            if item.sharedBytes > 0 { Text(L10n.format("共享占用 %@", displaySize(item.sharedBytes))).foregroundStyle(.orange) }
            Divider()
            Text(L10n.text(item.isFile || item.kind == .folder || item.kind == .git ?
                           "仅定位。请先核对内容、备份与共享情况。" :
                           "请先停止构建，核对项目和依赖，再使用项目工具清理。共享文件可能不释放空间。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(18).frame(width: 342).monospacedDigit()
    }
}

private struct SpaceConfirmation: View {
    let preview: SpacePreview
    let volumes: [StorageVolumeSnapshot]
    let privacy: Bool
    let valid: Bool
    let dismiss: () -> Void
    let confirm: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(L10n.text("移到废纸篓"), systemImage: "trash").font(.title2.bold())
            Text(L10n.text("可重建缓存 · 移入废纸篓后自动重建目录"))
            Text(L10n.text("下次使用可能需要重新下载。移到废纸篓不会立即释放空间。"))
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(preview.requests) { request in
                        if let path = request.cachePath, !privacy {
                            let volume = volumes.filter { VolumePathResolver.contains(path: path, in: $0.mountPath) }.max { $0.mountPath.count < $1.mountPath.count }
                            HStack { Text(volume?.name ?? "—"); Spacer(); Text(displaySize(request.displayBytes)).monospacedDigit().bold() }
                            Text(path).textSelection(.enabled).font(.callout).foregroundStyle(.secondary)
                            Divider()
                        }
                    }
                }
            }.frame(height: min(270, CGFloat(preview.requests.count) * 90))
            HStack {
                Text(!valid ? L10n.text("需要核对") : StorageReadScope.isReadOnly ? L10n.text("只读验收") : displaySize(preview.requests.reduce(0) { $0 + $1.displayBytes }))
                Spacer()
                Button(L10n.text("取消"), action: dismiss).keyboardShortcut(.cancelAction)
                Button(L10n.text("移到废纸篓"), role: .destructive, action: confirm).disabled(!valid || StorageReadScope.isReadOnly)
                    .accessibilityIdentifier("space-confirm")
            }
        }.padding(24).frame(width: 520)
    }
}
