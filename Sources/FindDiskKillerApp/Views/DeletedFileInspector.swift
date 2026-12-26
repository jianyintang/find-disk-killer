import FindDiskKillerCore
import SwiftUI

private struct DeletedFileAction: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
    var openDeletedFileInspector: @MainActor () -> Void {
        get { self[DeletedFileAction.self] }
        set { self[DeletedFileAction.self] = newValue }
    }
}

struct DeletedFileButton: View {
    @Environment(\.openDeletedFileInspector) private var open
    var body: some View {
        Button { open() } label: {
            ViewThatFits(in: .horizontal) {
                Label(L10n.text("检查已删除文件"), systemImage: "doc.text.magnifyingglass").fixedSize()
                Image(systemName: "doc.text.magnifyingglass").font(.system(size: 14, weight: .medium))
            }
        }
        .buttonStyle(AppActionButtonStyle(kind: .secondary, size: .compact))
        .accessibilityLabel(L10n.text("检查已删除文件"))
        .help(L10n.text("检查已删除但仍打开的文件"))
    }
}

struct DeletedFileInspector: View {
    let store: MonitorStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.instrumentReduceMotion) private var reduced
    @State private var query = ""
    @State private var apps: [MonitorStore.InspectionTarget] = []
    @State var selected: MonitorStore.InspectionTarget?
    @State var result: DeletedFileReport?
    @State private var request: UUID?
    @State private var stopped = false
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass").foregroundStyle(InstrumentInk.accent)
                Text(L10n.text("已删除但仍打开的文件")).font(.system(size: 16, weight: .semibold))
                Spacer()
                Button(L10n.text("完成")) { request = nil; dismiss() }
                    .buttonStyle(AppActionButtonStyle(kind: .secondary, size: .compact))
                    .keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 20).frame(height: 60)
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(InstrumentInk.secondary)
                        TextField(L10n.text("搜索应用"), text: $query).textFieldStyle(.plain).focused($searching)
                    }.padding(8).background(InstrumentInk.track, in: RoundedRectangle(cornerRadius: 8))
                    List(selection: Binding(get: { selected?.id }, set: { id in
                        guard let id, let app = apps.first(where: { $0.id == id }), id != selected?.id else { return }
                        request = nil
                        selected = app
                        result = nil
                        stopped = false
                    })) {
                        ForEach(apps) { app in
                            HStack {
                                Image(systemName: app.appBundlePath == nil ? "terminal" : "app")
                                Text(app.name).lineLimit(1).truncationMode(.middle)
                            }.frame(height: 23).tag(app.id).help(app.name)
                        }
                    }.listStyle(.plain).scrollContentBackground(.hidden)
                        .overlay { if apps.isEmpty { Text(L10n.text("暂无活动的应用")).font(.caption) } }
                }.padding(12).frame(width: 218)
                Divider()
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(selected?.name ?? L10n.text("选择应用")).font(.headline).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if request != nil {
                            Button(L10n.text("停止检查")) { stopped = true; request = nil }
                                .buttonStyle(AppActionButtonStyle(kind: .secondary, size: .compact))
                        } else {
                            Button(L10n.text(result == nil ? "开始检查" : "重新检查")) { stopped = false; request = UUID() }
                                .buttonStyle(AppActionButtonStyle(kind: .primary, size: .compact))
                                .disabled(selected == nil).keyboardShortcut(.defaultAction)
                        }
                    }
                    if request != nil || stopped {
                        Text(L10n.text(stopped ? "检查已停止" : "正在检查打开的文件"))
                            .font(.callout).foregroundStyle(InstrumentInk.secondary)
                    }
                    if let result {
                        DeletedFileResults(report: result)
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "doc.badge.clock").font(.system(size: 36, weight: .light))
                                .foregroundStyle(InstrumentInk.accent)
                            Text(L10n.text("检查应用仍在使用的已删除文件")).font(.headline)
                            Text(L10n.text("从左侧选择应用后开始检查。只读取文件信息，不会关闭应用或删除数据。"))
                                .font(.callout).foregroundStyle(InstrumentInk.secondary)
                                .multilineTextAlignment(.center).frame(maxWidth: 315)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Divider()
                    Text(L10n.text("分配量不等于可释放空间。其他进程、共享数据块或快照可能仍在使用这些数据。"))
                        .font(.caption).foregroundStyle(InstrumentInk.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(InstrumentInk.surface)
                    .animation(reduced ? nil : .easeInOut(duration: 0.16), value: result != nil)
            }
        }
        .foregroundStyle(InstrumentInk.strong).background(InstrumentInk.canvas).frame(width: 694, height: 480)
        .onAppear { searching = true }
        .task(id: Filter(query: query, revision: store.sampleRevision)) {
            let search = query
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(90)) }
            guard !Task.isCancelled else { return }
            let filtered = await store.inspectionTargets(matching: search)
            if !Task.isCancelled { apps = filtered }
        }
        .task(id: request) {
            guard let token = request, let selected else { return }
            let sessions = store.inspectionSessions(for: selected)
            let sampler = OpenFileSampler(budget: .init(maximumProcesses: 64, maximumFilesPerProcess: 2_048,
                                                        maximumDuration: .milliseconds(650)))
            guard let report = try? await sampler.inspectDeletedFiles(sessions: sessions),
                  !Task.isCancelled, token == request else { return }
            result = report
            request = nil
        }
    }

    private struct Filter: Equatable { let query: String; let revision: Int }
}

struct DeletedFileResults: View {
    let report: DeletedFileReport

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.format("已检查 %d / %d 个进程", report.sampled, report.requested))
                Spacer()
                Text(L10n.date(report.capturedAt, date: .omitted, time: .standard)).monospacedDigit()
            }.font(.caption).foregroundStyle(InstrumentInk.secondary)
            if report.state == .partial || report.state == .unavailable || report.state == .processEnded {
                Label(message, systemImage: "info.circle").font(.callout).foregroundStyle(InstrumentInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !report.files.isEmpty {
                HStack(spacing: 10) {
                    metric(L10n.text("文件数"), L10n.number(report.files.count))
                    metric(L10n.text("逻辑大小"), size(report.logical))
                    metric(L10n.text("分配量"), size(report.allocated))
                }.padding(12).background(InstrumentInk.canvas, in: RoundedRectangle(cornerRadius: 10))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(report.files) { file in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(file.name.isEmpty ? L10n.text("文件名不可用") : file.name)
                                        .lineLimit(1).truncationMode(.middle).font(.callout.weight(.medium))
                                    Text(L10n.format("PID %@ · %d 个描述符", file.pids.map { String($0) }.joined(separator: ", "), file.descriptors))
                                        .font(.caption).foregroundStyle(InstrumentInk.secondary)
                                }
                                Spacer(minLength: 0)
                                VStack(alignment: .trailing, spacing: 4) {
                                    Text(size(file.allocated)).font(.callout.weight(.medium))
                                    Text(L10n.format("逻辑 %@", size(file.logical))).font(.caption).foregroundStyle(InstrumentInk.secondary)
                                }.monospacedDigit().fixedSize()
                            }.accessibilityElement(children: .combine)
                            Divider()
                        }
                    }
                }
            } else if report.state == .complete {
                Label(L10n.text("本次未发现仍打开的已删除文件"), systemImage: "checkmark.circle")
                    .font(.callout).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Spacer(minLength: 0)
        }
    }

    private func size(_ value: UInt64?) -> String { value.map(ByteRateFormatter.bytes) ?? "—" }
    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption).foregroundStyle(InstrumentInk.secondary)
            Text(value).font(.system(size: 17, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
    private var message: String {
        if report.state == .processEnded { return L10n.text("应用进程已结束，请重新选择。") }
        if report.permissionLimited { return L10n.text("部分进程的文件信息受权限限制。") }
        if report.budgetLimited { return L10n.text("已达本次检查上限，结果可能不完整。") }
        return L10n.text("部分文件信息不可用，无法确认完整结果。")
    }
}
