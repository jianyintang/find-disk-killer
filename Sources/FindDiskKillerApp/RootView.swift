import FindDiskKillerCore
import SwiftUI

enum AppSection: String, CaseIterable, Hashable, Identifiable, Sendable {
    case overview = "现在"
    case processes = "应用"
    case directory = "目录"
    case agentStorage = "空间地图"
    case disks = "磁盘"
    case reports = "历史分析"

    var id: String { rawValue }
    var title: String { L10n.text(rawValue) }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .disks: "internaldrive"
        case .processes: "square.stack.3d.up"
        case .directory: "folder.badge.gearshape"
        case .agentStorage: "square.grid.3x3.square"
        case .reports: "chart.xyaxis.line"
        }
    }

    var navigationPlaceholderKind: SectionNavigationPlaceholderKind? {
        switch self {
        case .processes: .processes
        case .directory: nil
        case .agentStorage: nil
        case .reports: .history
        case .overview: .overview
        case .disks: .resources
        }
    }

    var showsMonitoringToolbar: Bool {
        self != .agentStorage
    }
}

enum SectionNavigationPlaceholderKind: Equatable, Sendable {
    case overview
    case processes
    case history
    case resources
}

enum MainSidebar {
    static func toolbarSpacing(for width: CGFloat?) -> CGFloat {
        // A 36 pt spacer in the unified compact toolbar puts the control's center
        // 25 pt from the divider at minimum width. Follow the divider point for point.
        let current = width ?? MainWindowMetrics.sidebarIdealWidth
        return 36 + max(0, current - MainWindowMetrics.sidebarMinimumWidth)
    }

    static func toggleTitle(visible: Bool) -> String {
        visible ? L10n.text("隐藏侧栏") : L10n.text("显示侧栏")
    }

    static func usesMaterial(effects: VisualEffectLevel, reduceTransparency: Bool, increasedContrast: Bool) -> Bool {
        effects.usesSurfaceMaterial && !reduceTransparency && !increasedContrast
    }
}

struct RootView: View {
    let store: MonitorStore
    let processDetailWindows: ProcessDetailWindowCoordinator
    let history: HistoryModel
    let navigation: AppNavigationCoordinator
    let updates: UpdateCoordinator
    let agentStorage: AgentStorageModel
    let storageMap: StorageMapModel
    let claudeNodeRuntime: ClaudeNodeRuntimeStatusModel
    let directoryWorkspace: DirectoryWorkspaceRuntime
    @Environment(\.instrumentReduceMotion) private var reduced
    @Namespace private var navigationSelection
    @AppStorage("main.sidebarVisible") private var sidebarVisible = true
    @State private var sidebarWidth = SidebarWidth()
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var dashboard = DashboardState()
    @State private var processSearchText = ""
    @State private var findProcessRequest = 0
    @State private var isWindowLiveResizing = false
    @Environment(\.visualEffectLevel) private var visualEffectLevel

    init(
        store: MonitorStore,
        processDetailWindows: ProcessDetailWindowCoordinator,
        history: HistoryModel,
        agentStorage: AgentStorageModel,
        storageMap: StorageMapModel,
        claudeNodeRuntime: ClaudeNodeRuntimeStatusModel,
        directoryWorkspace: DirectoryWorkspaceRuntime,
        navigation: AppNavigationCoordinator,
        updates: UpdateCoordinator
    ) {
        self.store = store
        self.processDetailWindows = processDetailWindows
        self.history = history
        self.agentStorage = agentStorage
        self.storageMap = storageMap
        self.claudeNodeRuntime = claudeNodeRuntime
        self.directoryWorkspace = directoryWorkspace
        self.navigation = navigation
        self.updates = updates
    }

    var body: some View {
        HSplitView {
            if sidebarVisible {
                VStack(spacing: 0) {
                    sidebarBrand
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(AppSection.allCases) { section in
                                if section == .overview || section == .agentStorage {
                                    Text(L10n.text(section == .overview ? "实时监测" : "存储与分析"))
                                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(InstrumentInk.secondary)
                                        .padding(.leading, 12).padding(.top, 18).padding(.bottom, 4)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                sidebarRow(title: section.title, glyph: section.navigationIcon, destination: .monitoring(section))
                            }
                        }.padding(.horizontal, 12)
                    }
                    Divider().opacity(0.56).padding(.horizontal, 18)
                    VStack(spacing: 2) {
                        sidebarRow(title: L10n.text("设置"), glyph: .preferences, destination: .settings)
                        sidebarRow(title: L10n.text("关于"), glyph: .information, destination: .about)
                    }.padding(12)
                }
                .frame(
                    minWidth: MainWindowMetrics.sidebarMinimumWidth,
                    idealWidth: MainWindowMetrics.sidebarIdealWidth,
                    maxWidth: MainWindowMetrics.sidebarMaximumWidth,
                    maxHeight: .infinity
                )
                .background(usesSidebarMaterial ? Color.clear : InstrumentDesign.Palette.sidebarTint)
                .background {
                    SidebarBackdrop(translucent: usesSidebarMaterial, width: sidebarWidth)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            ZStack {
                InstrumentCanvas()
                CachedPageHost(key: navigation.destination, hasPlaceholder: navigation.destination.hasPagePlaceholder) {
                    destinationDetail(navigation.destination)
                } placeholder: {
                    destinationPlaceholder(navigation.destination)
                }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Let the detail pane absorb window resizes, preserving the user's sidebar width.
                .layoutPriority(1)
                .navigationTitle("")
                .toolbar {
                    if #available(macOS 26.0, *) {
                        sidebarControls.sharedBackgroundVisibility(.hidden)
                    } else {
                        sidebarControls
                    }
                    if isShowingAuxiliaryPage || navigation.lastMonitoringDestination.showsMonitoringToolbar {
                        StatusToolbar(store: store)
                    } else {
                        if #available(macOS 26.0, *) {
                            ToolbarSpacer(.fixed, placement: .primaryAction)
                        } else {
                            ToolbarItem(placement: .primaryAction) {
                                Color.clear
                                    .frame(width: 28, height: 24)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
        }
        .focusedSceneValue(\.mainSidebarVisibility, $sidebarVisible)
        .focusedSceneValue(\.findProcessAction, navigation.destination == .monitoring(.processes) ? {
            findProcessRequest &+= 1
        } : nil)
        .onChange(of: store.monitoringEpoch) { _, _ in dashboard.resume() }
        .onDisappear { dashboard.resume() }
        .tint(InstrumentDesign.ColorRole.cpu)
        .environment(\.isWindowLiveResizing, isWindowLiveResizing)
        .transaction { transaction in
            if isWindowLiveResizing || visualEffectLevel.disablesMotion {
                transaction.disablesAnimations = true
            }
        }
        .background {
            ZStack {
                InstrumentWindowConfigurator(visualEffectLevel: visualEffectLevel)
                WindowLiveResizeObserver { isResizing in
                    updateWindowLiveResizeState(isResizing)
                }
            }
        }
    }

    private var sidebarControls: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            if sidebarVisible {
                SidebarSpacer(width: sidebarWidth)
            }
            SidebarToggle(visible: $sidebarVisible)
        }
    }

    private var usesSidebarMaterial: Bool {
        MainSidebar.usesMaterial(
            effects: visualEffectLevel, reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased
        )
    }

    private func updateWindowLiveResizeState(_ isResizing: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isWindowLiveResizing = isResizing
        }
    }

    private var sidebarBrand: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 32, height: 32).accessibilityHidden(true)
            Text("FindDiskKiller").font(.system(size: 16, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.82)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.top, 14)
        .overlay(alignment: .bottomLeading) {
            if !store.isCollecting || store.lastError != nil {
                let label = L10n.text(store.isCollecting ? "采集需要处理" : "采集已停止")
                Image(systemName: store.isCollecting ? "exclamationmark.circle.fill" : "stop.circle.fill")
                    .symbolRenderingMode(.palette).foregroundStyle(.white, InstrumentInk.caution)
                    .background(.background, in: Circle()).offset(x: 35, y: 1)
                    .accessibilityLabel(label).help(label)
            }
        }
    }

    private func sidebarRow(
        title: String,
        glyph: InstrumentGlyph,
        destination: SidebarDestination
    ) -> some View {
        let selected = navigation.destination == destination
        return Button {
            navigation.select(destination)
        } label: {
            HStack(spacing: 9) {
                glyph.illustration(25)
                    .scaleEffect(selected && !reduced ? 1.04 : 1)
                    .animation(reduced ? nil : InstrumentDesign.Motion.selection, value: selected)
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
                    .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
            }
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .padding(.horizontal, 9).contentShape(Rectangle())
        }
        .buttonStyle(NavigationRowStyle(selected: selected, namespace: navigationSelection,
                                        group: destination.navigationGroup))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(destination.id)
    }

    @ViewBuilder
    private func destinationDetail(_ destination: SidebarDestination) -> some View {
        switch destination {
        case .monitoring(let section):
            sectionDetail(section)
        case .settings:
            SettingsPage(
                store: store,
                history: history,
                navigation: navigation,
                updates: updates,
                agentStorage: agentStorage,
                nodeRuntime: claudeNodeRuntime
            )
        case .about:
            AboutPage(updates: updates)
        }
    }

    @ViewBuilder
    private func destinationPlaceholder(_ destination: SidebarDestination) -> some View {
        switch destination {
        case .monitoring(let section):
            if section.navigationPlaceholderKind != nil {
                SectionNavigationPlaceholder(
                    section: section,
                    snapshot: nil,
                    selectedRange: Bindable(store).selectedRange,
                    visibleProcessCount: store.processes.count,
                    searchText: processSearchText,
                    store: store, history: history
                )
            }
        case .settings:
            AuxiliaryPagePlaceholder(kind: .settings)
        case .about:
            AuxiliaryPagePlaceholder(kind: .about)
        }
    }

    private var isShowingAuxiliaryPage: Bool {
        switch navigation.destination {
        case .settings, .about: true
        case .monitoring: false
        }
    }

    @ViewBuilder
    private func sectionDetail(_ section: AppSection) -> some View {
        switch section {
        case .overview:
            OverviewView(store: store, state: dashboard, navigation: navigation, processDetailWindows: processDetailWindows)
        case .disks:
            DisksView(store: store, history: history, openMap: {
                navigation.showStorageMapFromDisk(storageMap)
            }, openSettings: { navigation.showSettings(.dataAndPrivacy) })
        case .processes:
            ProcessesView(
                store: store,
                searchText: $processSearchText,
                findRequest: findProcessRequest,
                processDetailWindows: processDetailWindows
            )
        case .directory:
            DirectoryWorkspaceView(store: store, runtime: directoryWorkspace)
        case .agentStorage:
            StorageMapView(
                store: store,
                model: storageMap,
                agentStorage: agentStorage,
                nodeRuntime: claudeNodeRuntime
            )
        case .reports:
            HistoryReportView(history: history) {
                navigation.showSettings(.dataAndPrivacy)
            }
        }
    }

}

private extension SidebarDestination {
    var hasPagePlaceholder: Bool {
        if case .monitoring(let section) = self { return section.navigationPlaceholderKind != nil }
        return true
    }

    var navigationGroup: Int {
        switch self {
        case .monitoring: 0
        case .settings, .about: 1
        }
    }
}

private struct NavigationRowStyle: ButtonStyle {
    let selected: Bool
    let namespace: Namespace.ID
    let group: Int
    @State private var hovered = false
    @Environment(\.instrumentReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        configuration.label
            .foregroundStyle(InstrumentInk.strong)
            .background {
                if selected {
                    shape.fill(InstrumentInk.strong.opacity(0.073))
                        .overlay(shape.strokeBorder(InstrumentInk.accent.opacity(0.10), lineWidth: 0.75))
                        .matchedGeometryEffect(id: group, in: namespace, properties: .position)
                }
                shape.fill(InstrumentInk.accent.opacity(configuration.isPressed ? 0.14 : hovered ? 0.065 : 0))
            }
            .scaleEffect(configuration.isPressed && !reduced ? 0.98 : 1)
            .onHover { hovered = $0 }
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: hovered)
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: configuration.isPressed)
            .animation(reduced ? nil : InstrumentDesign.Motion.selection, value: selected)
    }
}

private enum AuxiliaryPage: Equatable {
    case settings
    case about
}

private struct AuxiliaryPagePlaceholder: View {
    let kind: AuxiliaryPage

    var body: some View {
        switch kind {
        case .settings:
            SettingsPagePlaceholder()
        case .about:
            AboutPagePlaceholder()
        }
    }
}

/// Mirrors the Settings page (General pane) exactly by reusing the real Form
/// container: the system inset-grouped width, centering, group cards and
/// dividers therefore match the loaded page pixel for pixel. Only fixed
/// labels are shown as text; every value that would change is a neutral shape.
private struct SettingsPagePlaceholder: View {
    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(selection: .constant(.general))
                .allowsHitTesting(false)

            Form {
                Section {
                    settingsRow(labelWidth: 96, control: .picker)
                    settingsRow(labelWidth: 120, control: .toggle)
                    settingsRow(labelWidth: 150, control: .toggle)
                }

                Section(L10n.text("软件更新")) {
                    settingsRow(labelWidth: 124, control: .toggle)
                    settingsCaptionRow
                }

                Section {
                    settingsRow(labelWidth: 158, control: .toggle)
                    settingsRow(labelWidth: 116, control: .toggle, caption: true)
                    settingsRow(labelWidth: 96, control: .fieldWithSlider)
                }

                Section(L10n.text("视觉效果")) {
                    settingsRow(labelWidth: 96, control: .picker)
                }

                Section(L10n.text("Claude 官方清理")) {
                    settingsRow(labelWidth: 124, control: .text)
                    settingsRow(labelWidth: 96, control: .text)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(InstrumentCanvas())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(InstrumentCanvas())
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.format("正在准备%@…", L10n.text("设置")))
    }

    private enum Control {
        case picker
        case toggle
        case fieldWithSlider
        case text
    }

    private func settingsRow(
        labelWidth: CGFloat,
        control: Control,
        caption: Bool = false
    ) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 2.5)
                .fill(.quaternary.opacity(0.8))
                .frame(width: labelWidth, height: 10)
            Spacer(minLength: 12)
            Group {
                switch control {
                case .picker:
                    RoundedRectangle(cornerRadius: 5)
                        .fill(.quaternary.opacity(0.65))
                        .frame(width: 170, height: 24)
                case .toggle:
                    RoundedRectangle(cornerRadius: 11)
                        .fill(.quaternary.opacity(0.6))
                        .frame(width: 38, height: 22)
                case .fieldWithSlider:
                    VStack(alignment: .trailing, spacing: 6) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(.quaternary.opacity(0.65))
                            .frame(width: 64, height: 22)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(.quaternary.opacity(0.45))
                            .frame(width: 170, height: 4)
                    }
                case .text:
                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(.quaternary.opacity(0.55))
                        .frame(width: 130, height: 10)
                }
            }
            .accessibilityHidden(true)
        }
        .frame(height: caption ? 44 : 30)
    }

    private var settingsCaptionRow: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 2)
                .fill(.quaternary.opacity(0.5))
                .frame(width: 230, height: 8)
            Spacer(minLength: 12)
        }
        .frame(height: 30)
    }
}

/// Mirrors the About page exactly: brand header, update section, brand link
/// group and the "More information" group. Fixed labels render as text;
/// everything dynamic is a neutral shape.
private struct AboutPagePlaceholder: View {
    var body: some View {
        VStack(spacing: 0) {
            InstrumentPageHeader("关于") { EmptyView() }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 20) {
                        RoundedRectangle(cornerRadius: 18)
                            .fill(.quaternary)
                            .frame(width: 84, height: 84)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("FindDiskKiller")
                                .font(.title.bold())
                            RoundedRectangle(cornerRadius: 2.5)
                                .fill(.quaternary.opacity(0.65))
                                .frame(width: 120, height: 10)
                            RoundedRectangle(cornerRadius: 2.5)
                                .fill(.quaternary.opacity(0.5))
                                .frame(width: 260, height: 9)
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .instrumentSurface(elevated: true)

                    VStack(alignment: .leading, spacing: 10) {
                        Text(L10n.text("软件更新"))
                            .font(.headline)
                        VStack(spacing: 0) {
                            HStack(spacing: 16) {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(.quaternary.opacity(0.7))
                                    .frame(width: 34, height: 34)
                                VStack(alignment: .leading, spacing: 4) {
                                    RoundedRectangle(cornerRadius: 2.5)
                                        .fill(.quaternary.opacity(0.8))
                                        .frame(width: 72, height: 10)
                                    RoundedRectangle(cornerRadius: 2.5)
                                        .fill(.quaternary.opacity(0.55))
                                        .frame(width: 110, height: 8)
                                }
                                Spacer(minLength: 20)
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(.quaternary.opacity(0.7))
                                    .frame(width: 96, height: 28)
                            }
                            .padding(16)
                        }
                        .glassSurface(padding: 0)
                    }

                    VStack(spacing: 0) {
                        aboutLinkRow(title: L10n.text("官网"), descriptionWidth: 180)
                        Divider()
                        aboutLinkRow(title: "GitHub", descriptionWidth: 150)
                    }
                    .instrumentSurface()

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.text("更多信息"))
                            .font(.headline)
                        HStack(spacing: 18) {
                            aboutCompactLink(title: L10n.text("隐私政策"))
                            aboutCompactLink(title: L10n.text("获取支持"))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassSurface(padding: 16)
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, InstrumentDesign.Spacing.page)
                .padding(.bottom, InstrumentDesign.Spacing.page)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(InstrumentCanvas())
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.format("正在准备%@…", L10n.text("关于")))
    }

    private func aboutLinkRow(title: String, descriptionWidth: CGFloat) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 6)
                .fill(.quaternary)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.callout.weight(.medium))
                RoundedRectangle(cornerRadius: 2)
                    .fill(.quaternary.opacity(0.5))
                    .frame(width: descriptionWidth, height: 8)
            }
            Spacer(minLength: 12)
            RoundedRectangle(cornerRadius: 2.5)
                .fill(.quaternary.opacity(0.5))
                .frame(width: 90, height: 10)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(14)
    }

    private func aboutCompactLink(title: String) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 4)
                .fill(.quaternary)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            Text(title)
                .font(.callout)
            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
    }
}

private struct SidebarSpacer: View {
    let width: SidebarWidth

    var body: some View {
        // Keep the blank titlebar draggable and out of the button's accessibility frame.
        Color.clear.frame(width: MainSidebar.toolbarSpacing(for: width.current), height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct SidebarToggle: View {
    @Binding var visible: Bool

    var body: some View {
        let title = MainSidebar.toggleTitle(visible: visible)
        Button { visible.toggle() } label: {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(lineWidth: 1.4)
                Rectangle().frame(width: 1.2, height: 12).offset(x: 5.5)
                Image(systemName: visible ? "chevron.left" : "chevron.right")
                    .font(.system(size: 7, weight: .bold))
                    .frame(width: 10)
                    .offset(x: 6.5)
            }
            .frame(width: 18, height: 14)
            .frame(width: 30, height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(SidebarToggleStyle())
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("main.toggleSidebar")
    }
}

private struct SidebarToggleStyle: ButtonStyle {
    @State private var hovered = false
    @Environment(\.instrumentReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let active = hovered || configuration.isPressed || contrast == .increased
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        configuration.label
            .foregroundStyle(InstrumentInk.strong.opacity(active ? 1 : 0.78))
            .background(shape.fill(InstrumentInk.strong.opacity(configuration.isPressed ? 0.17 : hovered ? 0.09 : 0)))
            .contentShape(.focusEffect, shape)
            .onHover { hovered = $0 }
            .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: hovered)
    }
}

// A plain split pane has no floating glass enclosure. Keep its divider native, and
// restore it on attachment without invalidating the detail page during a drag.
@Observable private final class SidebarWidth {
    var current: CGFloat?
}

private struct SidebarBackdrop: NSViewRepresentable {
    let translucent: Bool
    let width: SidebarWidth
    @SceneStorage("main.sidebarWidth") private var restoredWidth = Double(MainWindowMetrics.sidebarIdealWidth)

    func makeNSView(context: Context) -> Backdrop {
        let material = Backdrop()
        material.material = .sidebar
        material.blendingMode = .behindWindow
        material.preferredWidth = width.current ?? restoredWidth
        material.widthChanged = { [width, $restoredWidth] value in
            width.current = value
            $restoredWidth.wrappedValue = value
        }
        return material
    }

    func updateNSView(_ view: Backdrop, context: Context) {
        view.isHidden = !translucent
    }

    final class Backdrop: NSVisualEffectView {
        private var restored = false
        var preferredWidth = MainWindowMetrics.sidebarIdealWidth
        var widthChanged: ((CGFloat) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            restored = false
            guard window != nil else { return }
            // HSplitView lays out the first divider at the minimum with a flexible detail pane.
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil else { return }
                var ancestor = superview
                while let view = ancestor {
                    if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 2 {
                        split.setPosition(preferredWidth, ofDividerAt: 0)
                        restored = true
                        return
                    }
                    ancestor = view.superview
                }
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if restored, newSize.width != preferredWidth,
               (MainWindowMetrics.sidebarMinimumWidth...MainWindowMetrics.sidebarMaximumWidth).contains(newSize.width) {
                preferredWidth = newSize.width
                widthChanged?(newSize.width)
            }
        }
    }
}

private struct InstrumentWindowConfigurator: NSViewRepresentable {
    let visualEffectLevel: VisualEffectLevel

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.configureWhenAttached(to: view, visualEffectLevel: visualEffectLevel)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.configure(window: nsView.window, visualEffectLevel: visualEffectLevel)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    final class Coordinator {
        private weak var configuredWindow: NSWindow?
        private var configuredVisualEffectLevel: VisualEffectLevel?
        private var isWaitingForAttachment = false

        func configureWhenAttached(to view: NSView, visualEffectLevel: VisualEffectLevel) {
            configure(window: view.window, visualEffectLevel: visualEffectLevel)
            guard configuredWindow == nil, !isWaitingForAttachment else { return }
            isWaitingForAttachment = true
            DispatchQueue.main.async { [weak self, weak view, visualEffectLevel] in
                guard let self else { return }
                self.isWaitingForAttachment = false
                self.configure(window: view?.window, visualEffectLevel: visualEffectLevel)
            }
        }

        func configure(window: NSWindow?, visualEffectLevel: VisualEffectLevel) {
            guard let window else { return }
            guard configuredWindow !== window
                    || configuredVisualEffectLevel != visualEffectLevel else { return }
            configuredWindow = window
            configuredVisualEffectLevel = visualEffectLevel
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isOpaque = !visualEffectLevel.usesCanvasMaterial
            // The visual effect view samples behind the sidebar. Back the divider with an
            // opaque window color so the desktop never shows through as a sharp line.
            window.backgroundColor = .windowBackgroundColor
            window.styleMask.insert(.fullSizeContentView)
            window.toolbarStyle = .unifiedCompact
            window.contentView?.needsDisplay = true
        }
    }
}

private struct SectionPreviewSnapshot: Sendable {
    let capturedAt: Date

    static func capture() -> Self {
        Self(capturedAt: Date())
    }
}

private struct SectionNavigationPlaceholder: View {
    let section: AppSection
    let snapshot: SectionPreviewSnapshot?
    @Binding var selectedRange: SampleRange
    let visibleProcessCount: Int
    let searchText: String
    let store: MonitorStore
    let history: HistoryModel
    @State private var placeholderHover = ProcessHoverCoordinator()

    var body: some View {
        Group {
            switch section.navigationPlaceholderKind {
            case .some(.overview):
                overviewPlaceholder
            case .some(.processes):
                processPlaceholder
            case .some(.history):
                HistoryReportNavigationPlaceholder()
            case .some(.resources):
                resourcePlaceholder
            case nil:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var overviewPlaceholder: some View {
        DashboardLayout(snapshot: nil, range: $selectedRange)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(sectionLoadingAccessibilityLabel)
    }

    private var processPlaceholder: some View {
        VStack(spacing: 0) {
            ProcessesPageHeader(selectedRange: $selectedRange, searchText: .constant(searchText))
            ProcessTable(processes: [], selectedProcessID: nil, pageSize: ProcessTable.appsPageSize,
                         hoverCoordinator: placeholderHover,
                         onSelect: { _ in }, isLoading: true, loadingCount: visibleProcessCount)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous)).instrumentSurface(elevated: true)
                .padding(.horizontal, InstrumentDesign.Spacing.page)
                .padding(.bottom, InstrumentDesign.Spacing.page)
        }.disabled(true).allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(processLoadingAccessibilityLabel)
    }

    private var processLoadingAccessibilityLabel: String {
        if let snapshot {
            return L10n.format(
                "正在刷新 · 上次结果 %@",
                L10n.date(snapshot.capturedAt, date: .omitted, time: .standard)
            )
        }
        return L10n.text("正在读取应用活动…")
    }

    private var resourcePlaceholder: some View {
        DisksView(store: store, history: history, preparing: true)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(sectionLoadingAccessibilityLabel)
    }

    private var sectionLoadingAccessibilityLabel: String {
        guard let snapshot else {
            return L10n.format("正在准备%@…", section.title)
        }
        return L10n.format(
            "正在刷新 · 上次结果 %@",
            L10n.date(snapshot.capturedAt, date: .omitted, time: .standard)
        )
    }

}

struct StatusToolbar: ToolbarContent {
    let store: MonitorStore

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                store.isCollecting ? store.stop() : store.start()
            } label: {
                (store.isCollecting ? InstrumentGlyph.stop : .play).icon(17, weight: 2.2)
            }
            .help(L10n.text(store.isCollecting ? "停止采集" : "开始采集"))
            .accessibilityLabel(L10n.text(store.isCollecting ? "停止采集" : "开始采集"))
        }
    }

}
