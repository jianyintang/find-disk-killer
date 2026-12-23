import FindDiskKillerCore
import SwiftUI

struct ProcessesView: View {
    let store: MonitorStore
    @Binding var searchText: String
    var findRequest = 0
    let processDetailWindows: ProcessDetailWindowCoordinator
    @Environment(\.openWindow) private var openWindow
    @State private var focusTableRequest = 0
    @State private var selection: ProcessActivity.ID?
    @State private var processHoverCoordinator = ProcessHoverCoordinator()

    var body: some View {
        VStack(spacing: 0) {
            ProcessesPageHeader(
                selectedRange: Bindable(store).selectedRange,
                searchText: $searchText,
                findRequest: findRequest,
                focusTable: { focusTableRequest &+= 1 }
            )

            LiveProcessesTable(
                store: store,
                searchText: searchText,
                focusTableRequest: focusTableRequest,
                selectedProcessID: selection,
                hoverCoordinator: processHoverCoordinator,
                onSelect: presentProcess
            )
            .padding(.top, InstrumentDesign.Spacing.related)
            .padding(.horizontal, InstrumentDesign.Spacing.page)
            .padding(.bottom, InstrumentDesign.Spacing.page)
        }
    }

    nonisolated static func filter(_ processes: [ProcessActivity], query: String) -> [ProcessActivity] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty else { return processes }
        return processes.filter {
            matches(name: $0.name, executablePath: $0.executablePath, query: normalizedQuery)
        }
    }

    nonisolated static func matches(name: String, executablePath: String, query: String) -> Bool {
        name.localizedCaseInsensitiveContains(query)
            || executablePath.localizedCaseInsensitiveContains(query)
    }

    private func presentProcess(_ process: ProcessActivity) {
        selection = process.id
        processHoverCoordinator.clearForSelection()
        let presentation = ProcessDetailPresentation(process: process, updatesLive: true)
        processDetailWindows.present(presentation)
        openWindow(id: "process-detail", value: process.id)
        processDetailWindows.activate(presentation)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            if selection == process.id { selection = nil }
        }
    }

}

struct ProcessesPageHeader: View {
    @FocusState private var searching: Bool
    @Binding var selectedRange: SampleRange
    @Binding var searchText: String
    var findRequest = 0
    var focusTable: () -> Void = {}

    var body: some View {
        InstrumentPageHeader("应用") {
            HStack(spacing: 12) {
                rangeControl
                    .frame(minWidth: 210, idealWidth: 260, maxWidth: 260)
                    .layoutPriority(2)
                processSearchField
                    .frame(minWidth: 170, idealWidth: 240, maxWidth: 240)
                    .layoutPriority(1)
                EvidenceLabel(
                    text: "I/O · CPU · 网络 · 当前用户可见",
                    symbol: "person.crop.circle.badge.checkmark"
                )
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var rangeControl: some View {
        SampleRangeControl(selection: $selectedRange)
    }

    private var processSearchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField(L10n.text("搜索应用或进程"), text: $searchText)
                .focused($searching)
                .onSubmit { focusTable() }
                .onKeyPress(.downArrow) {
                    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.hasMarkedText() { return .ignored }
                    focusTable()
                    return .handled
                }
                .onExitCommand {
                    if searchText.isEmpty { searching = false } else { searchText = "" }
                }
                .onChange(of: findRequest) { _, _ in
                    searching = true
                    DispatchQueue.main.async {
                        if searching, let editor = NSApp.keyWindow?.firstResponder as? NSTextView, !editor.hasMarkedText() {
                            editor.selectAll(nil)
                        }
                    }
                }
                .textFieldStyle(.plain)
                .lineLimit(1)

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(L10n.text("清除搜索"))
                .accessibilityLabel(L10n.text("清除搜索"))
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 32)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(searching ? Color.blue : Color.primary.opacity(0.12), lineWidth: searching ? 1.5 : 1)
        }
    }
}

private struct LiveProcessesTable: View {
    let store: MonitorStore
    let searchText: String
    let focusTableRequest: Int
    let selectedProcessID: ProcessActivity.ID?
    let hoverCoordinator: ProcessHoverCoordinator
    let onSelect: (ProcessActivity) -> Void

    var body: some View {
        ProcessTable(
            processes: store.processes,
            contentRevision: ProcessTableRevision(
                sample: store.processSummaryRevision,
                query: searchText
            ),
            selectedProcessID: selectedProcessID,
            focusTableRequest: focusTableRequest,
            pageSize: ProcessTable.appsPageSize,
            scrollAxes: [.horizontal, .vertical],
            hoverCoordinator: hoverCoordinator,
            onSelect: onSelect,
            isLoading: store.lastUpdatedAt == nil && searchText.isEmpty,
            emptyStateTitle: searchText.isEmpty ? nil : L10n.text("未找到匹配的应用"),
            emptyStateSymbol: searchText.isEmpty ? "waveform.path.ecg" : "magnifyingglass"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 12)).instrumentSurface()
    }
}
