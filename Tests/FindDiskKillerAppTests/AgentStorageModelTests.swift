import Foundation
import Darwin
import Testing
@testable import FindDiskKillerApp
@testable import FindDiskKillerCore

@Test func agentStorageMockTitlesAreStableAndRoleSpecific() {
    let chat = AgentStorageMockTitleCatalog.title(
        provider: .codex,
        nativeID: "thread-42",
        isSubagent: false
    )
    let repeated = AgentStorageMockTitleCatalog.title(
        provider: .codex,
        nativeID: "thread-42",
        isSubagent: false
    )
    let subagent = AgentStorageMockTitleCatalog.title(
        provider: .codex,
        nativeID: "thread-42",
        isSubagent: true
    )

    #expect(chat == repeated)
    #expect(chat != subagent)
    #expect(chat.rangeOfCharacter(from: .controlCharacters) == nil)
    #expect(!chat.contains("thread-42"))
}

@Test func agentStorageMockTitlesPreferenceDefaultsOffAndPersists() throws {
    let suiteName = "AgentStorageMockTitlesTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    #expect(!defaults.bool(forKey: AgentStoragePreferences.mockTitlesKey))
    defaults.set(true, forKey: AgentStoragePreferences.mockTitlesKey)
    #expect(defaults.bool(forKey: AgentStoragePreferences.mockTitlesKey))
}

@Test func agentStorageProjectionUsesMockTitlesForSearchAndRows() throws {
    let reference = Date(timeIntervalSince1970: 20_000_000)
    let family = makeFamily(
        id: "private-thread",
        updatedAt: reference.addingTimeInterval(-31 * 24 * 60 * 60),
        bytes: 10,
        title: "Sensitive Client Project"
    )
    let dataset = AgentStorageProviderDataset(
        provider: .codex,
        families: [family],
        globalItems: [],
        unattributedItems: []
    )
    let mockTitle = AgentStorageMockTitleCatalog.title(
        provider: .codex,
        nativeID: family.nativeThreadID,
        isSubagent: false
    )

    let result = try AgentStorageProjectionEngine.project(AgentStorageProjectionRequest(
        scope: .chats,
        dataset: dataset,
        scannedAt: reference,
        archiveFilter: .all,
        timeRange: .thirtyDays,
        selectedProject: nil,
        selectedGlobalCategory: nil,
        selectedUnattributedReason: nil,
        query: mockTitle,
        hidesPrivateDetails: true,
        expandedFamilies: [],
        chatPageIndex: 0,
        chatPageSize: 50,
        chatSortRules: [AgentStorageChatSortRule(field: .title, isReverse: false)],
        globalSortRules: [],
        unattributedSortRules: [],
        usesMockTitles: true
    ))

    guard case .chats(let rows, _, _, _) = result.content else {
        Issue.record("Expected a chat projection")
        return
    }
    #expect(rows.count == 1)
    #expect(rows[0].title == mockTitle)
    #expect(rows[0].project == L10n.text("已隐藏项目"))
    #expect(rows[0].title != family.title)
}

@Test func agentStorageBatchCleanupSearchUsesMockTitles() {
    let reference = Date(timeIntervalSince1970: 20_000_000)
    let family = makeFamily(
        id: "cleanup-thread",
        updatedAt: reference.addingTimeInterval(-31 * 24 * 60 * 60),
        bytes: 10,
        title: "Private Cleanup Topic"
    )
    let mockTitle = AgentStorageMockTitleCatalog.title(
        provider: .codex,
        nativeID: family.nativeThreadID,
        isSubagent: false
    )

    let result = AgentStorageBatchCleanupEngine.project(
        families: [family],
        timeRange: .thirtyDays,
        selectedProject: nil,
        query: mockTitle,
        relativeTo: reference,
        hidesPrivateDetails: false,
        usesMockTitles: true
    )

    #expect(result.families.map(\.id) == [family.id])
}

@Test func agentStorageInactiveRangesUseStrictClampedCutoffs() throws {
    let calendar = Calendar.current
    let reference = try #require(calendar.date(from: DateComponents(
        year: 2026,
        month: 7,
        day: 28,
        hour: 16,
        minute: 30
    )))

    for (range, dayCount) in [
        (AgentStorageTimeRange.oneDay, 1),
        (AgentStorageTimeRange.sevenDays, 7),
        (.thirtyDays, 30),
        (.ninetyDays, 90)
    ] {
        let cutoff = try #require(range.cutoffDate(relativeTo: reference))
        #expect(calendar.dateComponents([.day], from: cutoff, to: reference).day == dayCount)
        #expect(range.includes(updatedAt: cutoff.addingTimeInterval(-1), relativeTo: reference))
        #expect(!range.includes(updatedAt: cutoff, relativeTo: reference))
        #expect(!range.includes(updatedAt: cutoff.addingTimeInterval(1), relativeTo: reference))
    }
    #expect(AgentStorageTimeRange.all.cutoffDate(relativeTo: reference) == nil)
    #expect(AgentStorageTimeRange.all.includes(updatedAt: reference, relativeTo: reference))
    #expect(AgentStorageTimeRange.olderThan(days: 0).inactiveDays == 1)
    #expect(AgentStorageTimeRange.olderThan(days: 45).inactiveDays == 45)
    #expect(AgentStorageTimeRange.olderThan(days: 500).inactiveDays == 365)
}

@Test func agentStorageBatchRangeProtectsRecentAndActiveThreads() throws {
    let reference = Date(timeIntervalSince1970: 10_000_000)
    let recent = makeFamily(
        id: "recent",
        updatedAt: reference.addingTimeInterval(-60 * 60),
        bytes: 10
    )
    let exactCutoff = makeFamily(
        id: "exact-cutoff",
        updatedAt: reference.addingTimeInterval(-30 * 24 * 60 * 60),
        bytes: 20
    )
    let old = makeFamily(
        id: "old",
        updatedAt: reference.addingTimeInterval(-31 * 24 * 60 * 60),
        bytes: 30
    )
    let muchOlder = makeFamily(
        id: "much-older",
        updatedAt: reference.addingTimeInterval(-120 * 24 * 60 * 60),
        bytes: 40
    )
    let families = [recent, exactCutoff, old, muchOlder]

    #expect(AgentStorageBatchSelectionEngine.eligibleFamilyIDs(
        in: families,
        timeRange: .thirtyDays,
        relativeTo: reference
    ) == ["old", "much-older"])
    #expect(AgentStorageBatchSelectionEngine.eligibleFamilyIDs(
        in: families,
        timeRange: .olderThan(days: 90),
        relativeTo: reference
    ) == ["much-older"])
    #expect(AgentStorageBatchSelectionEngine.eligibleFamilyIDs(
        in: families,
        timeRange: .all,
        relativeTo: reference
    ).isEmpty)

    let dataset = AgentStorageProviderDataset(
        provider: .codex,
        families: families,
        globalItems: [],
        unattributedItems: []
    )
    let result = try AgentStorageProjectionEngine.project(AgentStorageProjectionRequest(
        scope: .chats,
        dataset: dataset,
        scannedAt: reference,
        archiveFilter: .all,
        timeRange: .thirtyDays,
        selectedProject: nil,
        selectedGlobalCategory: nil,
        selectedUnattributedReason: nil,
        query: "",
        hidesPrivateDetails: false,
        expandedFamilies: [],
        chatPageIndex: 0,
        chatPageSize: 50,
        chatSortRules: [
            AgentStorageChatSortRule(field: .updatedAt, isReverse: true),
            AgentStorageChatSortRule(field: .id, isReverse: false)
        ],
        globalSortRules: [],
        unattributedSortRules: []
    ))
    guard case .chats(let rows, let summary, _, _) = result.content else {
        Issue.record("Expected a chat projection")
        return
    }
    #expect(rows.map(\.familyID) == ["old", "much-older"])
    #expect(summary.mainThreadCount == 2)
    #expect(summary.chatBytes == 70)
}

@Test func agentStorageBatchCleanupOwnsAnIndependentProtectedScope() {
    let reference = Date(timeIntervalSince1970: 20_000_000)
    let recent = makeFamily(
        id: "recent",
        updatedAt: reference.addingTimeInterval(-2 * 24 * 60 * 60),
        bytes: 10,
        title: "Recent work",
        project: "Current"
    )
    let alpha = makeFamily(
        id: "alpha-old",
        updatedAt: reference.addingTimeInterval(-31 * 24 * 60 * 60),
        bytes: 20,
        title: "Alpha cleanup",
        project: "Alpha"
    )
    let beta = makeFamily(
        id: "beta-old",
        updatedAt: reference.addingTimeInterval(-90 * 24 * 60 * 60),
        bytes: 30,
        title: "Beta archive",
        project: "Beta"
    )

    #expect(AgentStorageBatchCleanupEngine.defaultTimeRange == .thirtyDays)
    let initial = AgentStorageBatchCleanupEngine.project(
        families: [recent, alpha, beta],
        timeRange: AgentStorageBatchCleanupEngine.defaultTimeRange,
        selectedProject: nil,
        query: "",
        relativeTo: reference,
        hidesPrivateDetails: false
    )
    #expect(initial.families.map(\.id) == ["alpha-old", "beta-old"])
    #expect(initial.projects == ["Alpha", "Beta"])

    let projectOnly = AgentStorageBatchCleanupEngine.project(
        families: [recent, alpha, beta],
        timeRange: .thirtyDays,
        selectedProject: "Beta",
        query: "archive",
        relativeTo: reference,
        hidesPrivateDetails: false
    )
    #expect(projectOnly.families.map(\.id) == ["beta-old"])

    let privacyProtected = AgentStorageBatchCleanupEngine.project(
        families: [alpha],
        timeRange: .thirtyDays,
        selectedProject: nil,
        query: "Alpha cleanup",
        relativeTo: reference,
        hidesPrivateDetails: true
    )
    #expect(privacyProtected.families.isEmpty)
}

@Test func agentStorageLargestSubagentsAreRankedByAllocatedSpace() {
    let date = Date(timeIntervalSince1970: 1_000)
    let family = AgentStorageThreadFamily(
        id: "family",
        provider: .codex,
        sourceID: "source",
        nativeThreadID: "root",
        title: "Root",
        project: "Project",
        updatedAt: date,
        isArchived: false,
        mainAllocatedBytes: 1,
        subagentAllocatedBytes: 60,
        familyOtherAllocatedBytes: 0,
        artifactCount: 3,
        path: nil,
        subagents: [
            makeSubagent(id: "recent-small", bytes: 10, updatedAt: date.addingTimeInterval(3)),
            makeSubagent(id: "old-large", bytes: 30, updatedAt: date),
            makeSubagent(id: "middle", bytes: 20, updatedAt: date.addingTimeInterval(2))
        ],
        composition: [:]
    )

    #expect(family.largestSubagents(limit: 2).map(\.id) == ["old-large", "middle"])
}

@Test func agentStorageCleanupValidatorRejectsChangedOrReplacedFiles() throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appending(path: "artifact.jsonl")
    try Data(repeating: 0x41, count: 4_096).write(to: url)

    let original = try cleanupArtifact(at: url)
    #expect(AgentStorageCleanupValidator.isStillEligible(original))

    try Data(repeating: 0x42, count: 8_192).write(to: url)
    #expect(!AgentStorageCleanupValidator.isStillEligible(original))

    try FileManager.default.removeItem(at: url)
    try Data(repeating: 0x41, count: 4_096).write(to: url)
    #expect(!AgentStorageCleanupValidator.isStillEligible(original))
}

@Test func agentStorageCleanupReviewDeduplicatesPhysicalArtifacts() throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "sessions/2026/08/03/rollout-thread.jsonl")
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data(repeating: 0x41, count: 4_096).write(to: url)
    let artifact = try cleanupArtifact(at: url, category: .conversation)
    let family = AgentStorageThreadFamily(
        id: "family",
        provider: .codex,
        sourceID: "source",
        nativeThreadID: "thread",
        title: "Thread",
        project: "Project",
        updatedAt: .now,
        isArchived: false,
        mainAllocatedBytes: artifact.allocatedBytes,
        subagentAllocatedBytes: 0,
        familyOtherAllocatedBytes: 0,
        artifactCount: 1,
        path: url.path,
        subagents: [],
        composition: [.conversation: artifact.allocatedBytes],
        cleanupArtifacts: [artifact, artifact],
        sourceKind: .codexHome,
        sourcePath: root.path
    )

    let review = AgentStorageCleanupReview(families: [family])
    #expect(review.artifacts == [artifact])
    #expect(review.reclaimableBytes == artifact.allocatedBytes)
    #expect(review.retainedBytes == 0)
}

@Test func agentStorageCurrentPageSelectionPreservesOtherPages() {
    let firstPage: Set<String> = ["family-1", "family-2"]
    let previousPageSelection: Set<String> = ["family-0"]

    let selected = AgentStorageBatchSelectionEngine.togglingCurrentPage(
        selectedIDs: previousPageSelection,
        pageFamilyIDs: firstPage
    )
    #expect(selected == ["family-0", "family-1", "family-2"])

    let deselected = AgentStorageBatchSelectionEngine.togglingCurrentPage(
        selectedIDs: selected,
        pageFamilyIDs: firstPage
    )
    #expect(deselected == previousPageSelection)
    #expect(AgentStorageBatchSelectionEngine.togglingCurrentPage(
        selectedIDs: previousPageSelection,
        pageFamilyIDs: []
    ) == previousPageSelection)
}

@Test func agentStorageCurrentPageSelectionReportsEmptyPartialAndCompleteStates() {
    let page: Set<String> = ["family-1", "family-2", "family-3"]

    #expect(AgentStorageBatchSelectionEngine.pageSelectionState(
        selectedIDs: ["family-on-another-page"],
        pageFamilyIDs: page
    ) == .none)
    #expect(AgentStorageBatchSelectionEngine.pageSelectionState(
        selectedIDs: ["family-2", "family-on-another-page"],
        pageFamilyIDs: page
    ) == .partial)
    #expect(AgentStorageBatchSelectionEngine.pageSelectionState(
        selectedIDs: page.union(["family-on-another-page"]),
        pageFamilyIDs: page
    ) == .all)
    #expect(AgentStorageBatchSelectionEngine.pageSelectionState(
        selectedIDs: [],
        pageFamilyIDs: []
    ) == .none)
}

@Test func agentStorageProjectionKeepsSearchedSubagentsUniqueWhenExpanded() throws {
    let date = Date(timeIntervalSince1970: 1_000)
    let family = AgentStorageThreadFamily(
        id: "family",
        provider: .codex,
        sourceID: "source",
        nativeThreadID: "root",
        title: "Unrelated root",
        project: "Project",
        updatedAt: date,
        isArchived: false,
        mainAllocatedBytes: 10,
        subagentAllocatedBytes: 20,
        familyOtherAllocatedBytes: 0,
        artifactCount: 2,
        path: nil,
        subagents: [makeSubagent(id: "needle", bytes: 20, updatedAt: date)],
        composition: [:]
    )
    let dataset = AgentStorageProviderDataset(
        provider: .codex,
        families: [family],
        globalItems: [],
        unattributedItems: []
    )

    for expandedFamilies: Set<String> in [[], [family.id]] {
        let result = try AgentStorageProjectionEngine.project(AgentStorageProjectionRequest(
            scope: .chats,
            dataset: dataset,
            scannedAt: date,
            archiveFilter: .all,
            timeRange: .all,
            selectedProject: nil,
            selectedGlobalCategory: nil,
            selectedUnattributedReason: nil,
            query: "needle",
            hidesPrivateDetails: false,
            expandedFamilies: expandedFamilies,
            chatPageIndex: 0,
            chatPageSize: 50,
            chatSortRules: [
                AgentStorageChatSortRule(field: .updatedAt, isReverse: true),
                AgentStorageChatSortRule(field: .id, isReverse: false)
            ],
            globalSortRules: [],
            unattributedSortRules: []
        ))
        guard case .chats(let rows, _, _, _) = result.content else {
            Issue.record("Expected a chat projection")
            continue
        }
        #expect(rows.map(\.id) == [family.id, "needle"])
        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(result.visibleIDs == Set([family.id, "needle"]))
    }
}

@Test func agentStorageProjectionBuildsOnlyTheRequestedThreadPage() throws {
    let families = (0..<125).map { index in
        AgentStorageThreadFamily(
            id: "family-\(index)",
            provider: .codex,
            sourceID: "source",
            nativeThreadID: "root-\(index)",
            title: "Thread \(index)",
            project: "Project",
            updatedAt: Date(timeIntervalSince1970: TimeInterval(index)),
            isArchived: false,
            mainAllocatedBytes: 1,
            subagentAllocatedBytes: 0,
            familyOtherAllocatedBytes: 0,
            artifactCount: 1,
            path: nil,
            subagents: [],
            composition: [:]
        )
    }
    let dataset = AgentStorageProviderDataset(
        provider: .codex,
        families: families,
        globalItems: [],
        unattributedItems: []
    )
    let result = try AgentStorageProjectionEngine.project(AgentStorageProjectionRequest(
        scope: .chats,
        dataset: dataset,
        scannedAt: Date(timeIntervalSince1970: 1_000),
        archiveFilter: .all,
        timeRange: .all,
        selectedProject: nil,
        selectedGlobalCategory: nil,
        selectedUnattributedReason: nil,
        query: "",
        hidesPrivateDetails: false,
        expandedFamilies: [],
        chatPageIndex: 1,
        chatPageSize: 50,
        chatSortRules: [
            AgentStorageChatSortRule(field: .updatedAt, isReverse: true),
            AgentStorageChatSortRule(field: .id, isReverse: false)
        ],
        globalSortRules: [],
        unattributedSortRules: []
    ))

    guard case .chats(let rows, let summary, _, let pagination) = result.content else {
        Issue.record("Expected a chat projection")
        return
    }
    #expect(rows.count == 50)
    #expect(rows.first?.id == "family-74")
    #expect(rows.last?.id == "family-25")
    #expect(summary.mainThreadCount == 125)
    #expect(pagination == AgentStorageChatPagination(pageIndex: 1, pageSize: 50, totalItems: 125))
    #expect(pagination.totalPages == 3)
    #expect(result.visibleIDs.count == 50)

    let clampedResult = try AgentStorageProjectionEngine.project(AgentStorageProjectionRequest(
        scope: .chats,
        dataset: dataset,
        scannedAt: Date(timeIntervalSince1970: 1_000),
        archiveFilter: .all,
        timeRange: .all,
        selectedProject: nil,
        selectedGlobalCategory: nil,
        selectedUnattributedReason: nil,
        query: "",
        hidesPrivateDetails: false,
        expandedFamilies: [],
        chatPageIndex: 99,
        chatPageSize: 50,
        chatSortRules: [
            AgentStorageChatSortRule(field: .updatedAt, isReverse: true),
            AgentStorageChatSortRule(field: .id, isReverse: false)
        ],
        globalSortRules: [],
        unattributedSortRules: []
    ))
    guard case .chats(let lastRows, _, _, let clampedPagination) = clampedResult.content else {
        Issue.record("Expected a clamped chat projection")
        return
    }
    #expect(clampedPagination.pageIndex == 2)
    #expect(lastRows.count == 25)
    #expect(lastRows.first?.id == "family-24")
    #expect(lastRows.last?.id == "family-0")
}

@Test func agentStorageSnapshotDecodesLegacyCacheWithoutDiagnostics() throws {
    let summary = AgentStorageProviderSummary(
        provider: .claude,
        exclusiveBytes: 0,
        chatBytes: 0,
        globalBytes: 0,
        unattributedBytes: 0,
        mainThreadBytes: 0,
        subagentBytes: 0,
        familyOtherBytes: 0,
        threadCount: 0,
        subagentCount: 0,
        sourceCount: 1,
        issueCount: 2,
        supportStatus: .partial
    )
    let snapshot = AgentStorageSnapshot(
        scannedAt: Date(timeIntervalSince1970: 1_000),
        families: [],
        globalItems: [],
        unattributedItems: [],
        providers: [summary],
        sources: [],
        coverage: AgentStorageCoverage(
            measuredBytes: 0,
            classifiedBytes: 0,
            measuredEntryCount: 0,
            skippedEntryCount: 0,
            unstableEntryCount: 0,
            overflowed: false,
            reconciliationDelta: 0,
            isComplete: false
        ),
        crossAgentSharedBytes: 0,
        diagnostics: [AgentStorageDiagnostic(
            id: "diagnostic",
            provider: .claude,
            sourceID: "source",
            kind: .sourceUnreadable,
            area: .dataSource,
            impact: .chatDiscovery
        )]
    )
    let encoded = try JSONEncoder().encode(snapshot)
    var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    object.removeValue(forKey: "diagnostics")
    var providers = try #require(object["providers"] as? [[String: Any]])
    providers[0].removeValue(forKey: "attributionStatus")
    providers[0].removeValue(forKey: "diagnosticCounts")
    providers[0].removeValue(forKey: "knownAffectedBytes")
    object["providers"] = providers

    let decoded = try JSONDecoder().decode(
        AgentStorageSnapshot.self,
        from: JSONSerialization.data(withJSONObject: object)
    )

    #expect(decoded.diagnostics.isEmpty)
    #expect(decoded.providers.first?.attributionStatus == .partial)
    #expect(decoded.providers.first?.diagnosticCounts.isEmpty == true)
    #expect(decoded.providers.first?.knownAffectedBytes == 0)
}

@Test func agentStorageQualityPresentationSeparatesPhysicalAndAttributionProblems() {
    let physical = AgentStorageDiagnostic(
        id: "physical",
        provider: .claude,
        sourceID: "source",
        kind: .changedDuringScan,
        area: .fileSystem,
        impact: .physicalMeasurement,
        affectedAllocatedBytes: 4_096
    )
    let attribution = AgentStorageDiagnostic(
        id: "attribution",
        provider: .claude,
        sourceID: "source",
        kind: .malformedTranscriptRecords,
        area: .mainChat,
        impact: .chatMetadata
    )
    let summary = AgentStorageProviderSummary(
        provider: .claude,
        exclusiveBytes: 4_096,
        chatBytes: 4_096,
        globalBytes: 0,
        unattributedBytes: 0,
        mainThreadBytes: 4_096,
        subagentBytes: 0,
        familyOtherBytes: 0,
        threadCount: 1,
        subagentCount: 0,
        sourceCount: 1,
        issueCount: 2,
        supportStatus: .partial,
        attributionStatus: .partial,
        knownAffectedBytes: 4_096
    )
    let coverage = AgentStorageCoverage(
        measuredBytes: 4_096,
        classifiedBytes: 4_096,
        measuredEntryCount: 1,
        skippedEntryCount: 0,
        unstableEntryCount: 1,
        overflowed: false,
        reconciliationDelta: 0,
        isComplete: false
    )

    let presentation = AgentStorageQualityPresentation(
        coverage: coverage,
        summary: summary,
        diagnostics: [physical, attribution]
    )

    #expect(!presentation.isPhysicalMeasurementComplete)
    #expect(presentation.totalDiagnosticCount == 2)
    #expect(presentation.physicalDiagnosticCount == 1)
    #expect(presentation.attributionDiagnosticCount == 1)
    #expect(presentation.attributionStatus == .partial)
    #expect(presentation.knownAffectedBytes == 4_096)
    #expect(!presentation.hasUnknownAffectedBytes)
}

private func makeSubagent(id: String, bytes: UInt64, updatedAt: Date) -> AgentStorageThreadNode {
    AgentStorageThreadNode(
        id: id,
        nativeID: id,
        parentID: "root",
        depth: 1,
        title: id,
        updatedAt: updatedAt,
        allocatedBytes: bytes,
        artifactCount: 1,
        path: nil
    )
}

private func makeFamily(
    id: String,
    updatedAt: Date,
    bytes: UInt64,
    title: String? = nil,
    project: String = "Project"
) -> AgentStorageThreadFamily {
    AgentStorageThreadFamily(
        id: id,
        provider: .codex,
        sourceID: "source",
        nativeThreadID: id,
        title: title ?? id,
        project: project,
        updatedAt: updatedAt,
        isArchived: false,
        mainAllocatedBytes: bytes,
        subagentAllocatedBytes: 0,
        familyOtherAllocatedBytes: 0,
        artifactCount: 1,
        path: nil,
        subagents: [],
        composition: [.conversation: bytes]
    )
}

private func cleanupArtifact(
    at url: URL,
    category: AgentStorageArtifactCategory? = nil
) throws -> AgentStorageCleanupArtifact {
    var value = stat()
    guard lstat(url.path, &value) == 0 else { throw CocoaError(.fileReadUnknown) }
    return AgentStorageCleanupArtifact(
        path: url.path,
        allocatedBytes: UInt64(max(0, value.st_blocks)) * 512,
        device: UInt64(value.st_dev),
        inode: UInt64(value.st_ino),
        logicalBytes: Int64(value.st_size),
        blocks: Int64(value.st_blocks),
        modifiedSeconds: Int64(value.st_mtimespec.tv_sec),
        modifiedNanoseconds: Int64(value.st_mtimespec.tv_nsec),
        category: category
    )
}

@MainActor
@Test func agentStorageEntryNeverScansWithoutAnExplicitAction() async throws {
    let suiteName = "AgentStorageConsentTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set(true, forKey: AgentStoragePreferences.analysisConsentKey)
    defaults.set(true, forKey: AgentStoragePreferences.autoScanKey)
    let probe = ImmediateAgentStorageScanProbe()
    let model = AgentStorageModel(defaults: defaults, cacheURL: nil) { configuration in
        await probe.scan(configuration)
    }

    model.enterFeature()
    model.enterFeature()
    model.resumeAfterWake()
    try await Task.sleep(for: .milliseconds(80))

    #expect(model.state == .idle)
    #expect(model.requiresAnalysis)
    #expect(await probe.callCount == 0)

    model.startAnalysis()
    try await waitUntil { model.state == .ready }

    #expect(!model.requiresAnalysis)
    #expect(await probe.callCount == 1)
}

@MainActor
@Test func agentStorageEntryDisplaysValidCacheWithoutScanning() async throws {
    let suiteName = "AgentStorageAuthorizedEntryTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set(true, forKey: AgentStoragePreferences.analysisConsentKey)
    defaults.set(true, forKey: AgentStoragePreferences.autoScanKey)
    let probe = ImmediateAgentStorageScanProbe()
    let cachedSnapshot = emptySnapshot(scannedAt: Date(timeIntervalSince1970: 123))
    let model = AgentStorageModel(defaults: defaults, initialSnapshot: cachedSnapshot) { configuration in
        await probe.scan(configuration)
    }

    model.enterFeature()
    model.enterFeature()
    model.resumeAfterWake()
    try await Task.sleep(for: .milliseconds(80))

    #expect(await probe.callCount == 0)
    #expect(model.snapshot == cachedSnapshot)
    #expect(model.state == .ready)
    #expect(!model.requiresAnalysis)
}

@MainActor
@Test func agentStorageWakeCancelsAnActiveAnalysisWithoutResumingIt() async throws {
    let suiteName = "AgentStorageWakeTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let probe = AgentStorageScanProbe()
    let cachedSnapshot = emptySnapshot(scannedAt: Date(timeIntervalSince1970: 123))
    let model = AgentStorageModel(defaults: defaults, initialSnapshot: cachedSnapshot) { configuration in
        try await probe.scan(configuration)
    }

    model.startAnalysis()
    try await waitUntil { await probe.callCount == 1 }
    await model.prepareForSleep()
    model.resumeAfterWake()
    model.enterFeature()
    try await Task.sleep(for: .milliseconds(80))

    #expect(await probe.callCount == 1)
    #expect(model.snapshot == cachedSnapshot)
    #expect(model.state == .stale)
}

@MainActor
@Test func agentStorageInvalidatedCacheReturnsToInvitationWithoutScanning() async throws {
    let suiteName = "AgentStorageInvalidationTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let probe = ImmediateAgentStorageScanProbe()
    let model = AgentStorageModel(
        defaults: defaults,
        initialSnapshot: emptySnapshot()
    ) { configuration in
        await probe.scan(configuration)
    }

    model.invalidateCachedResults()
    model.enterFeature()
    model.resumeAfterWake()
    try await Task.sleep(for: .milliseconds(80))

    #expect(model.snapshot == nil)
    #expect(model.requiresAnalysis)
    #expect(model.state == .idle)
    #expect(await probe.callCount == 0)
}

@MainActor
@Test func agentStorageCustomRootChangesInvalidateCacheWithoutScanning() async throws {
    let suiteName = "AgentStorageCustomRootTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    let root = FileManager.default.temporaryDirectory
        .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(
        at: root.appending(path: "sessions", directoryHint: .isDirectory),
        withIntermediateDirectories: true
    )
    let probe = ImmediateAgentStorageScanProbe()
    let model = AgentStorageModel(
        defaults: defaults,
        initialSnapshot: emptySnapshot()
    ) { configuration in
        await probe.scan(configuration)
    }

    model.addCustomRoot(root)
    model.enterFeature()
    try await Task.sleep(for: .milliseconds(80))
    #expect(model.snapshot == nil)
    #expect(await probe.callCount == 0)

    model.startAnalysis()
    try await waitUntil { model.state == .ready }
    let discoveredLocations = await probe.lastLocations
    #expect(discoveredLocations.contains { location in
        location.resolvedPath == agentStorageCanonicalPath(root)
            && location.origins.contains { $0.kind == .userAdded }
    })
    model.removeCustomRoot(root)
    model.enterFeature()
    try await Task.sleep(for: .milliseconds(80))
    #expect(model.snapshot == nil)
    #expect(await probe.callCount == 1)
}

@MainActor
@Test func agentStorageCustomRootPreservesItsConfiguredSymlinkPath() throws {
    let suiteName = "AgentStorageLogicalCustomRootTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let target = base.appending(path: "target", directoryHint: .isDirectory)
    let link = base.appending(path: "configured-codex", directoryHint: .isDirectory)
    defer {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: base)
    }
    try FileManager.default.createDirectory(
        at: target.appending(path: "sessions", directoryHint: .isDirectory),
        withIntermediateDirectories: true
    )
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let model = AgentStorageModel(defaults: defaults, cacheURL: nil)

    model.addCustomRoot(link)

    #expect(model.customRoots.map(\.path) == [link.standardizedFileURL.path])
}

@MainActor
@Test func agentStorageReanalysisKeepsCachedResultsUntilReplacementCompletes() async throws {
    let suiteName = "AgentStorageReanalysisCacheTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let probe = ControlledAgentStorageScanProbe()
    let cachedSnapshot = emptySnapshot(scannedAt: Date(timeIntervalSince1970: 123))
    let replacement = emptySnapshot(scannedAt: Date(timeIntervalSince1970: 456))
    let model = AgentStorageModel(defaults: defaults, initialSnapshot: cachedSnapshot) { configuration in
        await probe.scan(configuration, result: replacement)
    }

    model.startAnalysis()
    try await waitUntil { await probe.callCount == 1 }

    #expect(model.isScanning)
    #expect(model.snapshot == cachedSnapshot)

    await probe.finish()
    try await waitUntil { model.state == .ready }
    #expect(model.snapshot == replacement)
}

@MainActor
@Test func agentStorageRefreshWaitsForCancelledScanBeforeStartingAnother() async throws {
    let suiteName = "AgentStorageModelTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let probe = AgentStorageScanProbe()
    let model = AgentStorageModel(defaults: defaults) { configuration in
        try await probe.scan(configuration)
    }

    model.startAnalysis()
    try await waitUntil { await probe.callCount == 1 }
    model.startAnalysis()
    try await waitUntil { model.state == .ready }

    #expect(await probe.callCount == 2)
    #expect(await probe.maximumConcurrentCalls == 1)
    #expect(model.snapshot != nil)
    #expect(model.snapshotRevision == 1)
}

@MainActor
@Test func agentStorageStopRejectsLateResultFromCancelledGeneration() async throws {
    let suiteName = "AgentStorageModelTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let probe = AgentStorageScanProbe(returnsAfterCancellation: true)
    let model = AgentStorageModel(defaults: defaults, cacheURL: nil) { configuration in
        try await probe.scan(configuration)
    }

    model.startAnalysis()
    try await waitUntil { await probe.callCount == 1 }
    model.stop()
    try await waitUntil { await probe.activeCalls == 0 }

    #expect(model.snapshot == nil)
    #expect(model.snapshotRevision == 0)
    #expect(model.state == .stopped)
}

@MainActor
@Test func agentStorageRefreshRejectsLateProgressFromCancelledGeneration() async throws {
    let suiteName = "AgentStorageProgressTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let probe = LateAgentStorageProgressProbe()
    let model = AgentStorageModel(
        defaults: defaults,
        cacheURL: nil
    ) { configuration, progress in
        try await probe.scan(configuration, progress: progress)
    }

    model.startAnalysis()
    try await waitUntil { await probe.callCount == 1 }
    model.startAnalysis()
    try await waitUntil { model.state == .ready }
    try await waitUntil { model.progress.completedCount == 42 }
    try await Task.sleep(for: .milliseconds(250))

    #expect(model.progress.phase == .measuringEntries)
    #expect(model.progress.completedCount == 42)
    #expect(model.progress.totalCount == nil)
}

@MainActor
@Test func agentStorageStopRejectsProgressThatArrivesAfterCancellation() async throws {
    let suiteName = "AgentStorageStoppedProgressTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let probe = LateAgentStorageProgressProbe()
    let model = AgentStorageModel(
        defaults: defaults,
        cacheURL: nil
    ) { configuration, progress in
        try await probe.scan(configuration, progress: progress)
    }

    model.startAnalysis()
    try await waitUntil { await probe.callCount == 1 }
    model.stop()
    try await Task.sleep(for: .milliseconds(250))

    #expect(model.state == .stopped)
    #expect(model.progress.completedCount != 999)
}

@MainActor
@Test func agentStorageProgressNeverRegressesWithinTheActiveGeneration() async throws {
    let suiteName = "AgentStorageMonotonicProgressTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let model = AgentStorageModel(defaults: defaults) { _, progress in
        progress(AgentStorageScanProgress(
            phase: .validatingEntries,
            completedCount: 8,
            totalCount: 10
        ))
        progress(AgentStorageScanProgress(
            phase: .validatingEntries,
            completedCount: 3,
            totalCount: 10
        ))
        progress(AgentStorageScanProgress(
            phase: .measuringEntries,
            completedCount: 999,
            totalCount: 1_000
        ))
        return emptySnapshot()
    }

    model.startAnalysis()
    try await waitUntil { model.state == .ready }
    try await waitUntil { model.progress.phase == .validatingEntries }

    #expect(model.progress.completedCount == 8)
    #expect(model.progress.totalCount == 10)
}

@MainActor
@Test func agentStorageModelKeepsIndependentProviderProgress() async throws {
    let suiteName = "AgentStorageProviderProgressTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let model = AgentStorageModel(defaults: defaults) { _, progress in
        progress(AgentStorageScanProgress(
            phase: .attributingDatabase,
            completedCount: 128,
            provider: .codex,
            processedBytes: 4_096,
            databaseStage: .readingRecords
        ))
        progress(AgentStorageScanProgress(
            phase: .organizingResults,
            completedCount: 24,
            totalCount: 24,
            provider: .claude
        ))
        progress(AgentStorageScanProgress(
            phase: .organizingResults,
            completedCount: 0,
            totalCount: 48
        ))
        progress(AgentStorageScanProgress(
            phase: .organizingResults,
            completedCount: 48,
            totalCount: 48
        ))
        return emptySnapshot()
    }

    model.startAnalysis()
    try await waitUntil {
        model.progressByProvider[.codex]?.phase == .attributingDatabase
            && model.progressByProvider[.claude]?.phase == .organizingResults
            && model.progress.provider == nil
            && model.progress.completedCount == 48
    }

    #expect(model.progressByProvider[.codex]?.completedCount == 128)
    #expect(model.progressByProvider[.claude]?.completedCount == 24)
    #expect(model.progress.phase == .organizingResults)
}

@MainActor
@Test func agentStorageReanalyzesOnlyTheSelectedProviderAndPreservesTheOther() async throws {
    let suiteName = "AgentStorageProviderRefreshTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let initial = agentStorageProviderSnapshot(codexBytes: 100, claudeBytes: 200)
    let replacement = agentStorageProviderSnapshot(codexBytes: 150, claudeBytes: nil)
    let probe = AgentStorageProviderRefreshProbe(
        result: replacement,
        holdsPartialResult: true
    )
    let model = AgentStorageModel(
        defaults: defaults,
        initialSnapshot: initial,
        cacheURL: nil
    ) { configuration, progress in
        try await probe.scan(configuration: configuration, progress: progress)
    }
    let codexRevision = model.resultRevision(for: .codex)
    let claudeRevision = model.resultRevision(for: .claude)

    model.startAnalysis(provider: .codex)
    try await waitUntil {
        model.reanalyzingProviders.contains(.codex)
            && model.progressByProvider[.codex]?.completedCount == 4
    }

    #expect(model.snapshot == initial)
    #expect(!model.reanalyzingProviders.contains(.claude))
    #expect(model.progressByProvider[.claude] == nil)

    await probe.finishPartialScan()
    try await waitUntil { !model.reanalyzingProviders.contains(.codex) }
    #expect(await probe.providerSets == [Set([.codex])])
    #expect(model.snapshot?.providers.first { $0.provider == .codex }?.exclusiveBytes == 150)
    #expect(model.snapshot?.providers.first { $0.provider == .claude }?.exclusiveBytes == 200)
    #expect(model.snapshot?.coverage.measuredBytes == 350)
    #expect(model.resultRevision(for: .codex) == codexRevision + 1)
    #expect(model.resultRevision(for: .claude) == claudeRevision)
}

@MainActor
@Test func agentStorageFullAnalysisCancelsAnActiveProviderReanalysis() async throws {
    let suiteName = "AgentStorageProviderCancellationTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let initial = agentStorageProviderSnapshot(codexBytes: 100, claudeBytes: 200)
    let probe = AgentStorageProviderRefreshProbe(result: initial, partialDelay: .seconds(60))
    let model = AgentStorageModel(
        defaults: defaults,
        initialSnapshot: initial,
        cacheURL: nil
    ) { configuration, progress in
        try await probe.scan(configuration: configuration, progress: progress)
    }

    model.startAnalysis(provider: .claude)
    // Discovery now runs off the main actor. Wait for the partial scan itself,
    // otherwise this only tests cancellation of the pending discovery.
    try await waitUntil {
        model.reanalyzingProviders.contains(.claude) && model.progressByProvider[.claude]?.completedCount == 4
    }
    model.startAnalysis()
    try await waitUntil { model.state == .ready && model.reanalyzingProviders.isEmpty }

    let providerSets = await probe.providerSets
    #expect(providerSets.first == Set([.claude]))
    #expect(providerSets.last == Set(AgentStorageProvider.conversationProviders))
    #expect(model.snapshot == initial)
}

@MainActor
@Test func agentCleanupRefreshSurvivesAStoppedFullAnalysisAndPreservesOtherProviders() async throws {
    let suiteName = "AgentStorageCleanupRefreshTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let initial = agentStorageProviderSnapshot(codexBytes: 100, claudeBytes: 200)
    let replacement = agentStorageProviderSnapshot(codexBytes: 40, claudeBytes: nil)
    let probe = AgentStorageCleanupRefreshProbe(replacement: replacement)
    let model = AgentStorageModel(
        defaults: defaults,
        initialSnapshot: initial,
        cacheURL: nil
    ) { configuration, progress in
        try await probe.scan(configuration: configuration, progress: progress)
    }

    model.startAnalysis()
    try await waitUntil {
        let fullScanCount = await probe.fullScanCount
        return model.isScanning && fullScanCount == 1
    }
    model.refreshAfterCleanup(providers: [.codex])
    #expect(await probe.providerScanCount == 0)

    model.stop()
    try await waitUntil {
        let providerScanCount = await probe.providerScanCount
        return providerScanCount == 1
            && model.reanalyzingProviders.isEmpty
            && model.snapshot?.providers.first { $0.provider == .codex }?.exclusiveBytes == 40
    }

    #expect(model.snapshot?.providers.first { $0.provider == .claude }?.exclusiveBytes == 200)
    #expect(model.refreshErrorsByProvider[.codex] == nil)
    #expect(await probe.providerSets.last == [.codex])
}

@MainActor
@Test func agentCleanupRefreshFailureKeepsOtherProvidersAndReportsTheAffectedProvider() async throws {
    let suiteName = "AgentStorageCleanupRefreshFailureTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let initial = agentStorageProviderSnapshot(codexBytes: 100, claudeBytes: 200)
    let model = AgentStorageModel(
        defaults: defaults,
        initialSnapshot: initial,
        cacheURL: nil
    ) { configuration, _ in
        if configuration.providers == [.codex] {
            throw AgentStorageCleanupRefreshTestError.syncFailed
        }
        return initial
    }
    let codexRevision = model.resultRevision(for: .codex)

    model.refreshAfterCleanup(providers: [.codex])
    try await waitUntil { model.refreshErrorsByProvider[.codex] != nil }

    #expect(model.snapshot == initial)
    #expect(model.refreshErrorsByProvider[.codex] == "同步失败")
    #expect(model.refreshErrorsByProvider[.claude] == nil)
    #expect(model.resultRevision(for: .codex) == codexRevision)
}

@MainActor
@Test func agentStoragePersistsAndRestoresDeepAnalysisWithoutScanning() async throws {
    let suiteName = "AgentStorageCacheTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    let cacheURL = FileManager.default.temporaryDirectory
        .appending(path: "AgentStorageCache-\(UUID().uuidString).json")
    defer {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: cacheURL)
    }
    let expected = emptySnapshot(scannedAt: Date(timeIntervalSince1970: 456))
    let firstProbe = ImmediateAgentStorageScanProbe()
    let first = AgentStorageModel(
        defaults: defaults,
        cacheURL: cacheURL
    ) { configuration in
        _ = await firstProbe.scan(configuration)
        return expected
    }

    first.startAnalysis()
    try await waitUntil { first.state == .ready && FileManager.default.fileExists(atPath: cacheURL.path) }

    let secondProbe = ImmediateAgentStorageScanProbe()
    let restored = AgentStorageModel(
        defaults: defaults,
        cacheURL: cacheURL
    ) { configuration in
        await secondProbe.scan(configuration)
    }
    try await waitUntil { restored.snapshot == expected }

    #expect(restored.state == .ready)
    #expect(await secondProbe.callCount == 0)
}

@MainActor
@Test func agentStorageInvalidationRemovesPersistedDeepAnalysis() async throws {
    let suiteName = "AgentStorageCacheInvalidationTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    let cacheURL = FileManager.default.temporaryDirectory
        .appending(path: "AgentStorageCache-\(UUID().uuidString).json")
    defer {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: cacheURL)
    }
    try JSONEncoder().encode(emptySnapshot()).write(to: cacheURL, options: .atomic)
    let model = AgentStorageModel(defaults: defaults, cacheURL: cacheURL) { _ in
        emptySnapshot()
    }
    try await waitUntil { model.snapshot != nil }

    model.invalidateCachedResults()
    try await waitUntil { !FileManager.default.fileExists(atPath: cacheURL.path) }

    #expect(model.snapshot == nil)
    #expect(model.state == .idle)
}

private actor DetailScanProbe {
    var calls: [AgentStorageProvider] = []
    var finished: Set<AgentStorageProvider> = []
    func record(_ provider: AgentStorageProvider) { calls.append(provider) }
    func finish(_ provider: AgentStorageProvider) { finished.insert(provider) }
}

@MainActor
@Test func agentStorageMapDetailPauseSurvivesNavigationAndStopReleasesWaitingWorker() async throws {
    for provider in AgentStorageProvider.conversationProviders {
        #expect(provider.supportsBatchCleanup)
        #expect(provider.storageSourceID.agentStorageProvider == provider)
    }
    let probe = DetailScanProbe()
    let model = AgentStorageModel(cacheURL: nil) { configuration, _ in
        let provider = try #require(configuration.providers.first)
        let control = try #require(configuration.control)
        await probe.record(provider)
        do {
            try await Task.detached {
                try control.checkpoint()
            }.value
        } catch {
            await probe.finish(provider)
            throw error
        }
        await probe.finish(provider)
        return agentStorageProviderSnapshot(codexBytes: 123, claudeBytes: nil)
    }
    defer { model.stop() }
    for provider in [AgentStorageProvider.huggingFace, .lmStudio] {
        #expect(!provider.supportsBatchCleanup)
        #expect(StorageSourceDestination.destination(for: provider.storageSourceID) == .tailoredAnalysis)
        model.startAnalysis(provider: provider)
        #expect(model.runningProviders.isEmpty)
    }
    for provider in [AgentStorageProvider.codex, .claude] {
        model.startAnalysis(provider: provider)
        model.setPaused(true, for: provider)
        model.startAnalysis(provider: provider)
    }
    try await waitUntil { await probe.calls.count == 2 }
    #expect(model.runningProviders == [.codex, .claude])
    #expect(model.pausedProviders == [.codex, .claude])
    #expect(await probe.finished.isEmpty)
    model.stopDetail(.claude)
    try await waitUntil { await probe.finished == [.claude] }
    #expect(model.stoppedProviders == [.claude])
    #expect(model.pausedProviders == [.codex])
    #expect(model.isRunningDetail(.codex) && !model.isRunningDetail(.claude))
    model.setPaused(false, for: .codex)
    try await waitUntil { !model.isRunningDetail(.codex) }
    #expect(model.pausedProviders.isEmpty)
    #expect(model.snapshot?.providers.map(\.provider) == [.codex])
    #expect(await probe.calls.count == 2)
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(2),
    condition: @escaping () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !(await condition()) {
        guard clock.now < deadline else { throw AgentStorageModelTestError.timeout }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private actor AgentStorageScanProbe {
    private(set) var callCount = 0
    private(set) var activeCalls = 0
    private(set) var maximumConcurrentCalls = 0
    private let returnsAfterCancellation: Bool

    init(returnsAfterCancellation: Bool = false) {
        self.returnsAfterCancellation = returnsAfterCancellation
    }

    func scan(_ configuration: AgentStorageScanner.Configuration) async throws
        -> AgentStorageSnapshot {
        callCount += 1
        activeCalls += 1
        maximumConcurrentCalls = max(maximumConcurrentCalls, activeCalls)
        defer { activeCalls -= 1 }

        if callCount == 1 {
            do {
                try await Task.sleep(for: .seconds(10))
            } catch is CancellationError where returnsAfterCancellation {
                return emptySnapshot()
            }
        }
        return emptySnapshot()
    }
}

private actor ImmediateAgentStorageScanProbe {
    private(set) var callCount = 0
    private(set) var lastLocations: [AgentDataLocation] = []

    func scan(_ configuration: AgentStorageScanner.Configuration) -> AgentStorageSnapshot {
        callCount += 1
        lastLocations = configuration.agentDataLocations ?? []
        return emptySnapshot()
    }
}

private actor ControlledAgentStorageScanProbe {
    private(set) var callCount = 0
    private var continuation: CheckedContinuation<Void, Never>?

    func scan(
        _ configuration: AgentStorageScanner.Configuration,
        result: AgentStorageSnapshot
    ) async -> AgentStorageSnapshot {
        callCount += 1
        await withCheckedContinuation { continuation = $0 }
        return result
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }
}

private actor AgentStorageProviderRefreshProbe {
    private(set) var providerSets: [Set<AgentStorageProvider>] = []
    private let result: AgentStorageSnapshot
    private let partialDelay: Duration
    private let holdsPartialResult: Bool
    private var partialContinuation: CheckedContinuation<Void, Never>?

    init(
        result: AgentStorageSnapshot,
        partialDelay: Duration = .milliseconds(80),
        holdsPartialResult: Bool = false
    ) {
        self.result = result
        self.partialDelay = partialDelay
        self.holdsPartialResult = holdsPartialResult
    }

    func scan(
        configuration: AgentStorageScanner.Configuration,
        progress: @escaping @Sendable (AgentStorageScanProgress) -> Void
    ) async throws -> AgentStorageSnapshot {
        providerSets.append(configuration.providers)
        if configuration.providers.count == 1,
           let provider = configuration.providers.first {
            progress(.init(
                phase: .measuringEntries,
                completedCount: 4,
                totalCount: 10,
                provider: provider,
                processedBytes: 40
            ))
            if holdsPartialResult {
                await withCheckedContinuation { partialContinuation = $0 }
            } else {
                try await Task.sleep(for: partialDelay)
            }
        }
        return result
    }

    func finishPartialScan() {
        partialContinuation?.resume()
        partialContinuation = nil
    }
}

private actor AgentStorageCleanupRefreshProbe {
    private(set) var fullScanCount = 0
    private(set) var providerScanCount = 0
    private(set) var providerSets: [Set<AgentStorageProvider>] = []
    private let replacement: AgentStorageSnapshot

    init(replacement: AgentStorageSnapshot) {
        self.replacement = replacement
    }

    func scan(
        configuration: AgentStorageScanner.Configuration,
        progress: @escaping @Sendable (AgentStorageScanProgress) -> Void
    ) async throws -> AgentStorageSnapshot {
        providerSets.append(configuration.providers)
        if configuration.providers.count == 1,
           let provider = configuration.providers.first {
            providerScanCount += 1
            progress(.init(
                phase: .measuringEntries,
                completedCount: 1,
                totalCount: 1,
                provider: provider,
                processedBytes: 40
            ))
            return replacement
        }
        fullScanCount += 1
        try await Task.sleep(for: .seconds(60))
        return replacement
    }
}

private actor LateAgentStorageProgressProbe {
    private(set) var callCount = 0

    func scan(
        _ configuration: AgentStorageScanner.Configuration,
        progress: @escaping @Sendable (AgentStorageScanProgress) -> Void
    ) async throws -> AgentStorageSnapshot {
        callCount += 1
        if callCount == 1 {
            do {
                try await Task.sleep(for: .seconds(10))
            } catch is CancellationError {
                Task.detached {
                    try? await Task.sleep(for: .milliseconds(150))
                    progress(AgentStorageScanProgress(
                        phase: .organizingResults,
                        completedCount: 999,
                        totalCount: 1_000
                    ))
                }
                return emptySnapshot()
            }
        }
        progress(AgentStorageScanProgress(
            phase: .measuringEntries,
            completedCount: 42
        ))
        return emptySnapshot()
    }
}

private func emptySnapshot(scannedAt: Date = Date()) -> AgentStorageSnapshot {
    AgentStorageSnapshot(
        scannedAt: scannedAt,
        families: [],
        globalItems: [],
        unattributedItems: [],
        providers: [],
        sources: [],
        coverage: AgentStorageCoverage(
            measuredBytes: 0,
            classifiedBytes: 0,
            measuredEntryCount: 0,
            skippedEntryCount: 0,
            unstableEntryCount: 0,
            overflowed: false,
            reconciliationDelta: 0,
            isComplete: true
        ),
        crossAgentSharedBytes: 0
    )
}

private func agentStorageProviderSnapshot(
    codexBytes: UInt64?,
    claudeBytes: UInt64?
) -> AgentStorageSnapshot {
    let providers = [
        codexBytes.map { agentStorageProviderSummary(.codex, bytes: $0) },
        claudeBytes.map { agentStorageProviderSummary(.claude, bytes: $0) }
    ].compactMap { $0 }
    let measuredBytes = providers.reduce(UInt64(0)) { $0 + $1.exclusiveBytes }
    return AgentStorageSnapshot(
        scannedAt: Date(timeIntervalSince1970: Double(measuredBytes)),
        families: [],
        globalItems: [],
        unattributedItems: [],
        providers: providers,
        sources: [],
        coverage: AgentStorageCoverage(
            measuredBytes: measuredBytes,
            classifiedBytes: measuredBytes,
            measuredEntryCount: providers.count,
            skippedEntryCount: 0,
            unstableEntryCount: 0,
            overflowed: false,
            reconciliationDelta: 0,
            isComplete: true
        ),
        crossAgentSharedBytes: 0
    )
}

private func agentStorageProviderSummary(
    _ provider: AgentStorageProvider,
    bytes: UInt64
) -> AgentStorageProviderSummary {
    AgentStorageProviderSummary(
        provider: provider,
        exclusiveBytes: bytes,
        chatBytes: bytes,
        globalBytes: 0,
        unattributedBytes: 0,
        mainThreadBytes: bytes,
        subagentBytes: 0,
        familyOtherBytes: 0,
        threadCount: 1,
        subagentCount: 0,
        sourceCount: 1,
        issueCount: 0
    )
}

private enum AgentStorageModelTestError: Error {
    case timeout
}

private enum AgentStorageCleanupRefreshTestError: LocalizedError {
    case syncFailed

    var errorDescription: String? { "同步失败" }
}

private func agentStorageCanonicalPath(_ url: URL) -> String {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(url.path, &buffer) != nil else { return url.standardizedFileURL.path }
    let terminator = buffer.firstIndex(of: 0) ?? buffer.endIndex
    return String(decoding: buffer[..<terminator].map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

@Test func chatQueryCachePreservesExpansionSearchAndInvalidatesChangedInputs() throws {
    let date = Date(timeIntervalSince1970: 20_000_000)
    let family = AgentStorageThreadFamily(
        id: "root", provider: .codex, sourceID: "source", nativeThreadID: "root",
        title: "Root", project: "Project", updatedAt: date, isArchived: false,
        mainAllocatedBytes: 100, subagentAllocatedBytes: 20, familyOtherAllocatedBytes: 0,
        artifactCount: 2, path: nil,
        subagents: [makeSubagent(id: "needle", bytes: 20, updatedAt: date)], composition: [:]
    )
    let dataset = AgentStorageProviderDataset(provider: .codex, families: [family], globalItems: [], unattributedItems: [])
    func request(
        expanded: Set<String> = [], query: String = "", revision: Int? = 1,
        hidden: Bool = false, page: Int = 0, filter: AgentStorageArchiveFilter = .all,
        mock: Bool = false, project: String? = nil, sort: [AgentStorageChatSortRule] = []
    ) -> AgentStorageProjectionRequest {
        AgentStorageProjectionRequest(
            scope: .chats, dataset: dataset, scannedAt: date, archiveFilter: filter,
            timeRange: .all, selectedProject: project, selectedGlobalCategory: nil,
            selectedUnattributedReason: nil, query: query, hidesPrivateDetails: hidden,
            expandedFamilies: expanded, chatPageIndex: page, chatPageSize: 50,
            chatSortRules: sort, globalSortRules: [], unattributedSortRules: [],
            usesMockTitles: mock, snapshotRevision: revision
        )
    }
    let initial = try AgentStorageProjectionEngine.project(request())
    let cache = try #require(initial.chatQuery)
    for input in [
        request(expanded: ["root"]), request(query: "needle"), request(revision: 2),
        request(hidden: true), request(page: 100), request(filter: .archived),
        request(mock: true), request(project: "missing"),
        request(sort: [.init(field: .title, isReverse: true)]), request(revision: nil)
    ] {
        let cached = try AgentStorageProjectionEngine.project(input, cachedChatQuery: cache)
        let fresh = try AgentStorageProjectionEngine.project(input)
        #expect(cached.visibleIDs == fresh.visibleIDs)
        guard case .chats(let rows, let summary, let projects, let pagination) = cached.content,
              case .chats(let freshRows, let freshSummary, let freshProjects, let freshPagination) = fresh.content else {
            Issue.record("Expected chat projections")
            continue
        }
        #expect(rows == freshRows)
        #expect(summary == freshSummary)
        #expect(projects == freshProjects)
        #expect(pagination == freshPagination)
    }
    let expanded = try AgentStorageProjectionEngine.project(request(expanded: ["root"]), cachedChatQuery: cache)
    #expect(expanded.visibleIDs == ["root", "needle"])
    #expect(expanded.chatQuery?.childrenByFamilyID["root"]?.count == 1)
    let collapsed = try AgentStorageProjectionEngine.project(request(), cachedChatQuery: expanded.chatQuery)
    #expect(collapsed.visibleIDs == ["root"])
    let searched = try AgentStorageProjectionEngine.project(request(query: "needle"), cachedChatQuery: cache)
    #expect(searched.visibleIDs == ["root", "needle"])
}

@Test func chatQueryCacheBoundsChildrenToCurrentPage() throws {
    let date = Date(timeIntervalSince1970: 20_000_000)
    let families = (0..<3).map { index in
        AgentStorageThreadFamily(
            id: "root-\(index)", provider: .codex, sourceID: "source", nativeThreadID: "root",
            title: "Root \(index)", project: "Project", updatedAt: date, isArchived: false,
            mainAllocatedBytes: 100, subagentAllocatedBytes: 20, familyOtherAllocatedBytes: 0,
            artifactCount: 2, path: nil,
            subagents: [makeSubagent(id: "child-\(index)", bytes: 20, updatedAt: date)], composition: [:]
        )
    }
    let dataset = AgentStorageProviderDataset(provider: .codex, families: families, globalItems: [], unattributedItems: [])
    var cache: AgentStorageChatQuery?
    for page in 0..<3 {
        let request = AgentStorageProjectionRequest(
            scope: .chats, dataset: dataset, scannedAt: date, archiveFilter: .all, timeRange: .all,
            selectedProject: nil, selectedGlobalCategory: nil, selectedUnattributedReason: nil,
            query: "", hidesPrivateDetails: false, expandedFamilies: Set(families.map(\.id)),
            chatPageIndex: page, chatPageSize: 1,
            chatSortRules: [.init(field: .id, isReverse: false)], globalSortRules: [], unattributedSortRules: [],
            snapshotRevision: 1
        )
        let result = try AgentStorageProjectionEngine.project(request, cachedChatQuery: cache)
        cache = result.chatQuery
        #expect(cache?.childrenByFamilyID.count == 1)
        #expect(cache?.childrenByFamilyID["root-\(page)"]?.count == 1)
        #expect(result.visibleIDs == ["root-\(page)", "child-\(page)"])
    }
}

@Test func chatExpansionPerformanceProbe() throws {
    guard ProcessInfo.processInfo.environment["FDK_UI_PERFORMANCE_PROBE"] == "1" else { return }
    let date = Date(timeIntervalSince1970: 20_000_000)
    let families = (0..<10_000).map { makeFamily(id: "root-\($0)", updatedAt: date, bytes: UInt64($0 + 1)) }
    let dataset = AgentStorageProviderDataset(provider: .codex, families: families, globalItems: [], unattributedItems: [])
    let request = AgentStorageProjectionRequest(
        scope: .chats, dataset: dataset, scannedAt: date, archiveFilter: .all, timeRange: .all,
        selectedProject: nil, selectedGlobalCategory: nil, selectedUnattributedReason: nil,
        query: "", hidesPrivateDetails: false, expandedFamilies: ["root-9999"],
        chatPageIndex: 0, chatPageSize: 50, chatSortRules: [.init(field: .allocatedBytes, isReverse: true)],
        globalSortRules: [], unattributedSortRules: [], snapshotRevision: 1
    )
    let seed = try AgentStorageProjectionEngine.project(request)
    let clock = ContinuousClock()
    var cold: [Double] = []
    var warm: [Double] = []
    for iteration in 0..<12 {
        for cached in iteration.isMultiple(of: 2) ? [false, true] : [true, false] {
            let start = clock.now
            let result = try AgentStorageProjectionEngine.project(request, cachedChatQuery: cached ? seed.chatQuery : nil)
            let elapsed = start.duration(to: clock.now).components
            let ms = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
            #expect(result.visibleIDs.count == 50)
            if iteration > 1 {
                if cached { warm.append(ms) } else { cold.append(ms) }
            }
        }
    }
    print("FDK_UI_PERF chat_10000 full_query_ms=\(cold.sorted()[cold.count / 2]) cached_expansion_ms=\(warm.sorted()[warm.count / 2])")
}

@Test func antigravitySearchUsesVerifiedLabelsAndProtectsPrivateMetadata() throws {
    let family = AgentStorageThreadFamily(id: "verified", provider: .antigravity, sourceID: "test",
        nativeThreadID: "12345678-1234-4abc-8234-789012345678", title: "Workspace overview", project: "Orchid",
        updatedAt: Date(), isArchived: false, mainAllocatedBytes: 4096, subagentAllocatedBytes: 0,
        familyOtherAllocatedBytes: 0, artifactCount: 1, path: "/sample/conversations/example.db", subagents: [],
        composition: [.conversation: 4096], sourceKind: .localChats, sourcePath: "/sample/migrated", titleSource: .preview)
    let dataset = AgentStorageProviderDataset(provider: .antigravity, families: [family], globalItems: [], unattributedItems: [])
    func rows(_ query: String, hidden: Bool) throws -> [AgentStorageChatRow] {
        let result = try AgentStorageProjectionEngine.project(AgentStorageProjectionRequest(
            scope: .chats, dataset: dataset, scannedAt: Date(), archiveFilter: .all, timeRange: .all,
            selectedProject: nil, selectedGlobalCategory: nil, selectedUnattributedReason: nil, query: query,
            hidesPrivateDetails: hidden, expandedFamilies: [], chatPageIndex: 0, chatPageSize: 50,
            chatSortRules: [], globalSortRules: [], unattributedSortRules: [], usesMockTitles: false))
        guard case .chats(let matches, _, _, _) = result.content else { return [] }
        return matches
    }
    for query in ["Orchid", "Workspace overview", "migrated", "Antigravity CLI"] {
        #expect(try rows(query, hidden: false).first?.subtitle.contains("Orchid") == true)
        #expect(try rows(query, hidden: true).isEmpty)
    }
    #expect(try rows("12345678", hidden: false).count == 1)
    let hidden = try #require(rows("", hidden: true).first)
    #expect(!hidden.subtitle.contains("Orchid"))
    #expect(!hidden.subtitle.contains("12345678"))
    #expect(!hidden.title.contains(family.title))
}

@MainActor @Test func googleStorageSuccessiveDetailRefreshReconcilesSharedLinksAndUnlink() async throws {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let id = UUID().uuidString
    let root = home.appending(path: ".gemini/antigravity")
    let history = home.appending(path: ".gemini/history")
    let artifacts = root.appending(path: "brain/" + id)
    for folder in [root.appending(path: "conversations"), artifacts, history] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let original = root.appending(path: "conversations/" + id + ".pb")
    let link = history.appending(path: "shared")
    try Data(repeating: 1, count: 8192).write(to: original)
    try FileManager.default.linkItem(at: original, to: link)
    let suite = "googleStorage." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AgentStorageModel(defaults: defaults, cacheURL: nil,
        locationRepository: AgentDataLocationRepository(defaults: defaults, homeDirectory: home, environment: [:]))
    for provider in [AgentStorageProvider.antigravity, .gemini] {
        model.startAnalysis(provider: provider)
        try await waitUntil { model.reanalyzingProviders.isEmpty }
    }
    let combined = try #require(model.snapshot)
    #expect(combined.crossAgentSharedBytes == 8192)
    #expect(combined.totalBytes == 8192)
    try FileManager.default.removeItem(at: link)
    model.startAnalysis(provider: .gemini)
    try await waitUntil { model.reanalyzingProviders.isEmpty }
    let refreshed = try #require(model.snapshot)
    #expect(refreshed.crossAgentSharedBytes == 0)
    #expect(refreshed.totalBytes == 8192)
    #expect(refreshed.families.count == 1)
    #expect(refreshed.coverage.measuredBytes == refreshed.totalBytes)
}

@Test func allConversationAgentsRespectPageFilterAndCleanupSelection() throws {
    let date = Date()
    #expect(Set(AgentStorageProvider.conversationProviders) == [.codex, .claude, .openCode, .pi, .gemini, .antigravity, .ollama])
    for provider in AgentStorageProvider.conversationProviders {
        let families = (0..<6).map { index -> AgentStorageThreadFamily in
            let id = "session-\(index)"
            let item = AgentStorageCleanupArtifact(path: id, allocatedBytes: 2048, device: 1, inode: UInt64(index),
                logicalBytes: 512, blocks: 4, modifiedSeconds: 100, modifiedNanoseconds: 0, category: .conversation)
            return AgentStorageThreadFamily(id: id, provider: provider, sourceID: provider == .ollama ? "ollama.desktop" : "store",
                nativeThreadID: id, title: index < 4 ? "match" : "other", project: "Unit", updatedAt: date, isArchived: false,
                mainAllocatedBytes: 2048, subagentAllocatedBytes: 0, familyOtherAllocatedBytes: 0, artifactCount: 1,
                path: nil, subagents: [], composition: [.conversation: 2048], cleanupArtifacts: provider.usesTranscriptTrash ? [item] : [], sourceKind: .localChats)
        }
        let dataset = AgentStorageProviderDataset(provider: provider, families: families, globalItems: [], unattributedItems: [])
        var selected = Set<String>()
        for page in 0...1 {
            let result = try AgentStorageProjectionEngine.project(AgentStorageProjectionRequest(
                scope: .chats, dataset: dataset, scannedAt: date, archiveFilter: .all, timeRange: .all,
                selectedProject: nil, selectedGlobalCategory: nil, selectedUnattributedReason: nil, query: "match",
                hidesPrivateDetails: false, expandedFamilies: [], chatPageIndex: page, chatPageSize: 2,
                chatSortRules: [], globalSortRules: [], unattributedSortRules: [], usesMockTitles: false))
            guard case .chats(let rows, let summary, _, _) = result.content else { Issue.record("Expected chats"); continue }
            let ids = AgentStorageBatchSelectionEngine.pageFamilyIDs(in: rows)
            #expect(ids.count == 2)
            #expect(summary.selectableIDs == Set(families.prefix(4).map(\.id)))
            selected = AgentStorageBatchSelectionEngine.togglingCurrentPage(selectedIDs: selected, pageFamilyIDs: ids)
        }
        #expect(selected == Set(families.prefix(4).map(\.id)))
    }
}
