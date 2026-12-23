import FindDiskKillerCore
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
    #expect(ProcessTableLayoutContract.loadingRowCount == 6)
    #expect(ProcessTableLayoutContract.headerHeight == 34)
    #expect(ProcessTableLayoutContract.rowHeight == 56)
}

@Test func secondaryPagesUseTheNowHeaderLayoutContract() {
    #expect(InstrumentPageHeaderLayout.minimumHeight == 62)
    #expect(InstrumentPageHeaderLayout.horizontalPadding == InstrumentDesign.Spacing.page)
    #expect(InstrumentPageHeaderLayout.topPadding == OverviewLayoutContract.pageTopPadding)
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
