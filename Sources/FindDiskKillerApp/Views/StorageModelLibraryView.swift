import FindDiskKillerCore
import SwiftUI

private extension StorageModelAsset.Kind {
    var label: String {
        switch self {
        case .model: L10n.text("模型")
        case .dataset: L10n.text("数据集")
        case .space: L10n.text("Spaces 仓库")
        case .transfer: L10n.text("Xet 传输缓存")
        case .shared: L10n.text("Hub 共享存储")
        case .incomplete: L10n.text("未完成下载")
        case .other: L10n.text("其他缓存与元数据")
        }
    }

    var icon: String {
        switch self {
        case .model: "cpu"
        case .dataset: "square.stack.3d.up"
        case .space: "rectangle.on.rectangle"
        case .transfer: "arrow.up.arrow.down"
        case .shared: "cylinder.split.1x2"
        case .incomplete: "arrow.down.circle.dotted"
        case .other: "archivebox"
        }
    }
}

/// The detail is a projection of the ledger used by the map.
struct StorageModelLibraryView: View {
    let source: StorageSourceID
    let model: StorageMapModel
    let back: () -> Void
    @State private var projected = false
    @State private var query = ""
    @State private var visible = [StorageComponent]()
    @State private var categories = [StorageModelAsset.Kind: UInt64]()
    @State private var selected: StorageModelAsset.Kind?
    @AppStorage(AgentStoragePreferences.hidePrivateDetailsKey) private var privacy = false
    @Environment(\.instrumentReduceMotion) private var reduced
    private var result: StorageSourceResult? { model.snapshot?.result(for: source) }
    private var scanning: Bool { model.isAnalyzingSource(source) }
    private struct Key: Hashable {
        let source: StorageSourceID
        let revision: UInt64
        let query: String
        let kind: StorageModelAsset.Kind?
        let privacy: Bool
    }
    private var key: Key { Key(source: source, revision: model.resultRevision(for: source), query: query, kind: selected, privacy: privacy) }
    private var kinds: [StorageModelAsset.Kind] { [.model, .shared, .dataset, .space, .transfer, .incomplete, .other] }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Button(action: back) { Label(L10n.text("返回空间地图"), systemImage: "chevron.left") }
                    .buttonStyle(AppActionButtonStyle(kind: .secondary)).keyboardShortcut("[", modifiers: .command)
                    .accessibilityIdentifier("model-library-back")
                Spacer()
                if let error = model.refreshErrorsBySource[source] {
                    StatusNotice(messages: [error], symbol: "exclamationmark.triangle")
                } else if result?.isComplete == false {
                    Text(L10n.text("结果不完整")).foregroundStyle(InstrumentInk.caution)
                }
                if scanning { ProgressView().controlSize(.small) }
                Button {
                    if scanning { model.stopAnalysis(sourceID: source) } else { model.startAnalysis(sourceID: source) }
                } label: {
                    (scanning ? InstrumentGlyph.stop : .refresh).label(L10n.text(scanning ? "停止分析" : "重新分析"))
                }.buttonStyle(AppActionButtonStyle(kind: .secondary))
                    .disabled(scanning && !model.reanalyzingSourceIDs.contains(source))
                    .accessibilityIdentifier("model-library-refresh")
            }.frame(height: 40)
            HStack(spacing: 14) {
                StorageSourceBrandIcon(sourceID: source, fallbackSymbol: "cpu", size: 44)
                VStack(alignment: .leading, spacing: 5) {
                    Text(AgentStorageProvider(rawValue: source.rawValue)?.productName ?? source.rawValue).font(.title2.bold())
                    Text(L10n.text("模型库")).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    Text(result.map { AgentStorageSizeFormatter.string($0.allocatedBytes) } ?? "—")
                        .font(.system(size: 24, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text(L10n.text("总占用")).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            chip(nil)
                            ForEach(kinds.filter { categories[$0] != nil }, id: \.self) { kind in chip(kind) }
                        }
                    }
                    if !privacy { TextField(L10n.text("搜索"), text: $query).frame(maxWidth: 170) }
                }.padding(12)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { component in
                            row(component)
                            Divider().padding(.leading, 60)
                        }
                    }
                }.overlay {
                    if visible.isEmpty && projected && !scanning {
                        Text(L10n.text(!query.isEmpty ? "没有匹配结果" : result?.components.first?.modelAsset == nil
                                      && result?.allocatedBytes != 0 ? "重新分析以查看模型明细" : "暂无数据"))
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                Label(L10n.text("按磁盘分配空间统计，硬链接只计一次，符号链接不跟随。"), systemImage: "info.circle")
                    .foregroundStyle(.secondary).font(.caption).padding(14)
            }.glassSurface(padding: 0)
        }.padding(20)
            .task(id: key) { await project() }
    }

    private func project() async {
        let request = key
        let components = result?.components ?? []
        let worker = Task.detached(priority: .userInitiated) {
            var sizes = [StorageModelAsset.Kind: UInt64]()
            var rows = [StorageComponent]()
            for component in components {
                if Task.isCancelled { break }
                guard let asset = component.modelAsset else { continue }
                if asset.kind == .other && component.allocatedBytes == 0 { continue }
                let sum = sizes[asset.kind, default: 0].addingReportingOverflow(component.allocatedBytes)
                sizes[asset.kind] = sum.overflow ? .max : sum.partialValue
                if let kind = request.kind, asset.kind != kind { continue }
                if request.privacy || request.query.isEmpty || asset.relativePath.localizedStandardContains(request.query)
                    || asset.name?.localizedStandardContains(request.query) == true { rows.append(component) }
            }
            return (sizes, rows)
        }
        let (sizes, rows) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, request == key else { return }
        categories = sizes
        if let selected, sizes[selected] == nil { self.selected = nil }
        visible = rows
        projected = true
    }

    private func chip(_ kind: StorageModelAsset.Kind?) -> some View {
        Button { selected = kind } label: {
            HStack(spacing: 6) {
                Text(kind?.label ?? L10n.text("全部"))
                if let kind, let bytes = categories[kind] {
                    Text(AgentStorageSizeFormatter.string(bytes)).font(.caption.monospacedDigit())
                }
            }.fixedSize().padding(.horizontal, 10).frame(height: 30)
        }.buttonStyle(SidebarItemStyle(selected: selected == kind, indicator: false))
            .animation(reduced ? nil : .easeOut(duration: 0.15), value: selected)
    }

    private func row(_ component: StorageComponent) -> some View {
        let asset = component.modelAsset
        let kind = asset?.kind ?? .other
        let path = component.rootPath.map { URL(fileURLWithPath: $0).appending(path: asset?.relativePath ?? "").path }
        return HStack(spacing: 14) {
            Image(systemName: kind.icon).accessibilityHidden(true).font(.title3).foregroundStyle(InstrumentInk.accent)
                .frame(width: 32, height: 32).background(InstrumentInk.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 4) {
                Text(privacy ? kind.label : asset?.name ?? kind.label).fontWeight(.medium)
                Text(privacy ? L10n.text("仅分析") : path ?? kind.label).font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(AgentStorageSizeFormatter.string(component.allocatedBytes)).fontWeight(.semibold).monospacedDigit()
            if !privacy, let path { StorageFinderButton(path: path) }
        }.padding(.horizontal, 16).frame(height: 60)
    }
}
