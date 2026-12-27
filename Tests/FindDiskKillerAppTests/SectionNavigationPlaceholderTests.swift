import FindDiskKillerCore
import Foundation
import Testing
@testable import FindDiskKillerApp

@Test func historyAnalysisUsesItsDedicatedNavigationPlaceholder() {
    #expect(AppSection.reports.navigationPlaceholderKind == .history)
}

@Test func agentStorageNeverUsesANavigationSkeleton() {
    #expect(AppSection.agentStorage.navigationPlaceholderKind == nil)
    #expect(AppSection.agentStorage.title == L10n.text("空间地图"))
    #expect(AppSection.agentStorage.symbol == "square.grid.3x3.square")
}

@Test func deferredSectionsKeepTheirPurposeBuiltNavigationPlaceholders() {
    #expect(AppSection.processes.navigationPlaceholderKind == .processes)
    #expect(AppSection.overview.navigationPlaceholderKind == .overview)
    #expect(AppSection.disks.navigationPlaceholderKind == .resources)
}

@Test func overviewSkeletonUsesTheLoadedOverviewLayoutContract() {
    #expect(OverviewLayoutContract.metricColumnCount == 4)
    #expect(OverviewLayoutContract.metricTileCount == 4)
    #expect(OverviewLayoutContract.columns(587) == 2)
    #expect(OverviewLayoutContract.columns(588) == 4)
    #expect(OverviewLayoutContract.isStacked(787))
    #expect(!OverviewLayoutContract.isStacked(788))
    #expect(OverviewLayoutContract.applicationRowLimit == 12)
    #expect(OverviewLayoutContract.contentSpacing == 12)
}

@Test func compactDashboardKeepsTheActiveSortMetricVisible() {
    for width in [500, 579, 580, 581, 787, 788, 789] {
        for key in [ProcessSortKey.readCurrent, .cpuCurrent, .writeTotal] {
            let columns = OverviewLayoutContract.additionalColumns(width: .init(width), sortedBy: key)
            #expect(columns.contains(key))
            #expect(columns.count == (width < 580 ? 1 : width < 788 ? 2 : 3))
        }
    }
}

@Test func appsSkeletonUsesTheLoadedProcessTableLayoutContract() {
    #expect(ProcessTableLayoutContract.loadingRowCount(pageSize: 20, knownCount: 0) == 20)
    #expect(ProcessTableLayoutContract.loadingRowCount(pageSize: 20, knownCount: 3) == 3)
    #expect(ProcessTableLayoutContract.loadingRowCount(pageSize: 20, knownCount: 300) == 20)
    #expect(ProcessTableLayoutContract.headerHeight == 34)
    #expect(ProcessTableLayoutContract.rowHeight == 56)
}

@Test func secondaryPagesUseTheNowHeaderLayoutContract() {
    #expect(InstrumentPageHeaderLayout.minimumHeight == 48)
    #expect(InstrumentPageHeaderLayout.horizontalPadding == InstrumentDesign.Spacing.page)
    #expect(InstrumentPageHeaderLayout.titleSize == 24)
    for width: CGFloat in [420, 640, 1_200] {
        for height: CGFloat in [0, 32, 64] {
            let title = CGSize(width: 124, height: height == 64 ? 52 : 32)
            let controls = height == 0 ? CGSize.zero : CGSize(width: 530, height: height)
            let layout = InstrumentPageHeaderResponsiveLayout.placement(width: width, title: title, controls: controls)
            #expect(InstrumentPageHeaderLayout.topPadding + layout.titleY + InstrumentPageHeaderLayout.titleLine / 2 == 36)
            #expect(layout.height >= layout.controlsY + controls.height)
            #expect(layout.height >= layout.titleY + title.height)
            if layout.stacked { #expect(layout.controlsY >= layout.titleY + title.height) }
        }
    }
    #expect(InstrumentPageHeaderLayout.wideSpacing == 18)
}

@Test func pageHeaderUsesOneRowWhenItsCachedIdealContentFits() {
    #expect(
        InstrumentPageHeaderResponsiveLayout.usesHorizontalLayout(
            availableWidth: 820,
            titleWidth: 72,
            trailingWidth: 730
        )
    )
    #expect(
        !InstrumentPageHeaderResponsiveLayout.usesHorizontalLayout(
            availableWidth: 819,
            titleWidth: 72,
            trailingWidth: 730
        )
    )
}

@Test func agentStorageOwnsItsOnlyToolbarActivityControl() {
    #expect(!AppSection.agentStorage.showsMonitoringToolbar)
    #expect(AppSection.overview.showsMonitoringToolbar)
    #expect(AppSection.processes.showsMonitoringToolbar)
    #expect(AppSection.disks.showsMonitoringToolbar)
    #expect(AppSection.reports.showsMonitoringToolbar)
}

@Test func sidebarToolbarFollowsTheDividerWhilePreservingWindowControls() {
    let minimum = MainWindowMetrics.sidebarMinimumWidth
    let ideal = MainWindowMetrics.sidebarIdealWidth
    let maximum = MainWindowMetrics.sidebarMaximumWidth
    let initial = MainSidebar.toolbarSpacing(for: nil)
    #expect(initial == MainSidebar.toolbarSpacing(for: ideal))
    for width in [minimum, ideal, maximum] {
        #expect(width - MainSidebar.toolbarSpacing(for: width) == ideal - initial)
    }
    #expect(MainSidebar.toolbarSpacing(for: 0) == MainSidebar.toolbarSpacing(for: minimum))
}

@Test func sidebarRetainsOriginalIllustrationsInNavigationOrder() {
    let icons = AppSection.allCases.map(\.navigationIcon) + [.preferences, .information]
    #expect(icons.compactMap(\.artwork) == ["monitor", "apps", "folder", "scan", "storage", "timeline", "adjust", "info"])
}

@Test func sidebarMaterialHonorsAccessibilityAndLowEffects() {
    for effects in VisualEffectLevel.allCases {
        #expect(MainSidebar.usesMaterial(effects: effects, reduceTransparency: false, increasedContrast: false)
            == (effects != .low))
        #expect(!MainSidebar.usesMaterial(effects: effects, reduceTransparency: true, increasedContrast: false))
        #expect(!MainSidebar.usesMaterial(effects: effects, reduceTransparency: false, increasedContrast: true))
    }
}

@Test func defaultWindowWidthSupportsTheTwoProviderOverview() {
    #expect(
        MainWindowMetrics.defaultWidth
            >= MainWindowMetrics.sidebarIdealWidth + MainWindowMetrics.providerOverviewContentWidth
    )
    #expect(MainWindowMetrics.defaultWidth > MainWindowMetrics.minimumWidth)
}

@Test func actionButtonsKeepAReadableVerticalRhythmAtEverySize() {
    #expect(AppActionButtonSize.compact.minimumHeight == 30)
    #expect(AppActionButtonSize.regular.minimumHeight == 34)
    #expect(AppActionButtonSize.large.minimumHeight == 38)
}

@Test func storageCompositionKeepsSharedBytesSeparateAndRejectsStaleTotals() {
    #expect(StorageCompositionScale(total: 100, sourceBytes: [20, 65])?.unattributed == 15)
    #expect(StorageCompositionScale(total: 85, sourceBytes: [20, 65])?.unattributed == 0)
    #expect(StorageCompositionScale(total: nil, sourceBytes: [20]) == nil)
    #expect(StorageCompositionScale(total: 0, sourceBytes: []) == nil)
    #expect(StorageCompositionScale(total: 80, sourceBytes: [20, 65]) == nil)
    #expect(StorageCompositionScale(total: .max, sourceBytes: [.max, 1]) == nil)
}

@Test func storageRingKeepsSmallSlicesAndDoesNotClaimSharedOrEmptyAreas() {
    let slices = StorageRingSlice.make([(.codex, 50), (.chrome, 0), (.npm, 1), (.homebrew, 24)], total: 100)
    #expect(slices.map(\.id) == [.codex, .npm, .homebrew])
    #expect(slices.last?.end == 0.75)
    #expect(StorageRingSlice.make([(.codex, 100), (.npm, 1)], total: 100).isEmpty)
    #expect(StorageRingSlice.make([(.codex, 100)], total: 0).isEmpty)
    func hit(_ x: Double, _ y: Double) -> StorageSourceID? {
        StorageRingSlice.hit(.init(x: x, y: y), diameter: 100, thickness: 15, in: slices)
    }
    #expect(hit(50, 50) == nil)
    #expect(hit(99, 99) == nil)
    #expect(hit(50, 4) == .codex)
    #expect(hit(49, 96) == .npm)
    #expect(hit(21, 79) == .homebrew)
    #expect(hit(21, 21) == nil)
}
