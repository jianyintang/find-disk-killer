import FindDiskKillerCore
import Foundation
import Observation

enum AgentStorageLoadState: Equatable {
    case idle
    case scanning(startedAt: Date)
    case ready
    case stale
    case stopped
    case failed(String)
}

@MainActor
@Observable
final class AgentStorageModel {
    private(set) var snapshot: AgentStorageSnapshot?
    private(set) var snapshotRevision = 0
    private(set) var resultRevisionsByProvider: [AgentStorageProvider: UInt64] = [:]
    private(set) var state: AgentStorageLoadState
    private(set) var progress = AgentStorageScanProgress(phase: .discoveringSources)
    private(set) var progressByProvider: [AgentStorageProvider: AgentStorageScanProgress] = [:]
    private(set) var reanalyzingProviders: Set<AgentStorageProvider> = []
    private(set) var refreshErrorsByProvider: [AgentStorageProvider: String] = [:]
    private(set) var generation = 0
    private(set) var stoppedProviders = Set<AgentStorageProvider>()
    private(set) var pausedProviders = Set<AgentStorageProvider>()
    private var activeProviders = Set<AgentStorageProvider>()
    @ObservationIgnored private var scanControls = [AgentStorageProvider: AgentScanControl]()

    var runningProviders: [AgentStorageProvider] {
        let current = AgentStorageProvider.conversationProviders.filter { isRunningDetail($0) }
        return current.filter { !pausedProviders.contains($0) } + current.filter(pausedProviders.contains)
    }

    func isRunningDetail(_ provider: AgentStorageProvider) -> Bool {
        (isScanning && activeProviders.contains(provider)) || reanalyzingProviders.contains(provider)
    }

    func setPaused(_ paused: Bool, for provider: AgentStorageProvider) {
        guard isRunningDetail(provider), let control = scanControls[provider] else { return }
        let affected = isScanning ? activeProviders : [provider]
        if paused { pausedProviders.formUnion(affected) } else { pausedProviders.subtract(affected) }
        control.setPaused(paused)
    }

    func stopDetail(_ provider: AgentStorageProvider) {
        if isScanning && activeProviders.contains(provider) { stoppedProviders.formUnion(activeProviders); stop(); return }
        guard reanalyzingProviders.contains(provider) else { return }
        stoppedProviders.insert(provider)
        providerGenerations[provider, default: 0] += 1
        providerScanTasks.removeValue(forKey: provider)?.cancel()
        scanControls.removeValue(forKey: provider)?.cancel()
        pausedProviders.remove(provider)
        reanalyzingProviders.remove(provider)
        progressByProvider.removeValue(forKey: provider)
    }

    private(set) var customRootError: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let locationRepository: AgentDataLocationRepository
    @ObservationIgnored private let cacheURL: URL?
    @ObservationIgnored private let snapshotCacheWriter = SnapshotCacheWriter<AgentStorageSnapshot>()
    @ObservationIgnored private var cacheRevision: UInt64 = 0
    @ObservationIgnored private let scanAction: @Sendable (
        AgentStorageScanner.Configuration,
        @escaping @Sendable (AgentStorageScanProgress) -> Void
    ) async throws -> AgentStorageSnapshot
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var providerScanTasks: [AgentStorageProvider: Task<Void, Never>] = [:]
    @ObservationIgnored private var providerGenerations: [AgentStorageProvider: Int] = [:]
    @ObservationIgnored private var pendingProviderRefreshes = Set<AgentStorageProvider>()
    @ObservationIgnored private var cacheLoadTask: Task<Void, Never>?
    init(
        defaults: UserDefaults = .standard,
        initialSnapshot: AgentStorageSnapshot? = nil,
        cacheURL: URL? = AgentStorageModel.defaultCacheURL,
        locationRepository: AgentDataLocationRepository? = nil,
        scanAction: @escaping @Sendable (
            AgentStorageScanner.Configuration,
            @escaping @Sendable (AgentStorageScanProgress) -> Void
        ) async throws -> AgentStorageSnapshot = { configuration, progress in
                try await AgentStorageScanner(configuration: configuration).scan(progress: progress)
            }
    ) {
        self.defaults = defaults
        self.locationRepository = locationRepository ?? AgentDataLocationRepository(defaults: defaults)
        self.cacheURL = cacheURL
        snapshot = initialSnapshot
        resultRevisionsByProvider = Dictionary(uniqueKeysWithValues:
            (initialSnapshot?.providers ?? []).map { ($0.provider, 1) }
        )
        state = initialSnapshot == nil ? .idle : .ready
        self.scanAction = scanAction
        if initialSnapshot == nil, cacheURL != Self.defaultCacheURL { enterFeature() }
    }

    func enterFeature() {
        if snapshot == nil, cacheRevision == 0, cacheLoadTask == nil, !isScanning, reanalyzingProviders.isEmpty, let cacheURL {
            cacheLoadTask = Task { [weak self] in
                guard let cached = await Self.loadSnapshot(from: cacheURL), !Task.isCancelled,
                      let self, self.snapshot == nil, !self.isScanning else { return }
                self.snapshot = cached
                self.snapshotRevision &+= 1
                self.incrementResultRevisions(for: Set(cached.providers.map(\.provider)))
                self.state = .ready
                self.cacheLoadTask = nil
            }
        }
    }

    convenience init(
        defaults: UserDefaults = .standard,
        initialSnapshot: AgentStorageSnapshot? = nil,
        cacheURL: URL? = AgentStorageModel.defaultCacheURL,
        locationRepository: AgentDataLocationRepository? = nil,
        scanAction: @escaping @Sendable (AgentStorageScanner.Configuration) async throws
            -> AgentStorageSnapshot
    ) {
        self.init(
            defaults: defaults,
            initialSnapshot: initialSnapshot,
            cacheURL: cacheURL,
            locationRepository: locationRepository
        ) { configuration, _ in
            try await scanAction(configuration)
        }
    }

    var isScanning: Bool {
        if case .scanning = state { return true }
        return false
    }

    var scanStartedAt: Date? {
        if case .scanning(let startedAt) = state { return startedAt }
        return nil
    }

    var customRoots: [URL] {
        AgentStoragePreferences.customRoots(defaults: defaults)
    }

    var requiresAnalysis: Bool {
        snapshot == nil && !isScanning && reanalyzingProviders.isEmpty
    }

    func resultRevision(for provider: AgentStorageProvider) -> UInt64 {
        resultRevisionsByProvider[provider, default: 0]
    }

    func startAnalysis() { startAnalysis(providers: Set(AgentStorageProvider.conversationProviders)) }

    private func startAnalysis(providers: Set<AgentStorageProvider>) {
        cancelProviderAnalyses()
        cacheLoadTask?.cancel()
        cacheLoadTask = nil
        let previousTask = scanTask
        previousTask?.cancel()
        generation += 1
        let requestedGeneration = generation
        let control = AgentScanControl()
        activeProviders = providers
        stoppedProviders.subtract(providers)
        for provider in providers { scanControls[provider] = control }
        progress = AgentStorageScanProgress(phase: .discoveringSources)
        progressByProvider = Dictionary(uniqueKeysWithValues: providers.map {
            ($0, AgentStorageScanProgress(phase: .discoveringSources, provider: $0))
        })
        refreshErrorsByProvider = [:]
        state = .scanning(startedAt: Date())
        scanTask = Task { [weak self] in
            await previousTask?.value
            guard let self, !Task.isCancelled, self.generation == requestedGeneration else {
                return
            }
            defer {
                if self.generation == requestedGeneration {
                    self.activeProviders = []
                    self.pausedProviders.subtract(providers)
                    for provider in providers where self.scanControls[provider] === control {
                        self.scanControls.removeValue(forKey: provider)
                    }
                }
            }
            do {
                let locations = await Task.detached(priority: .userInitiated) { [repository = self.locationRepository] in
                    repository.locations()
                }.value
                try Task.checkCancellation()
                var configuration = AgentStorageScanner.Configuration(homeDirectory: StorageReadScope.home,
                    additionalRoots: self.customRoots, includesDesktopData: true, providers: providers,
                    maximumConcurrentProviders: 1, agentDataLocations: locations)
                configuration.control = control
                let snapshot = try await self.scanAction(configuration) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.accept(progress, for: requestedGeneration)
                    }
                }
                guard !Task.isCancelled, self.generation == requestedGeneration else {
                    return
                }
                self.snapshot = snapshot
                self.snapshotRevision &+= 1
                self.incrementResultRevisions(for: Set(snapshot.providers.map(\.provider)))
                self.state = .ready
                self.scanTask = nil
                await self.persistSnapshot(snapshot)
                self.drainPendingProviderRefreshes()
            } catch is CancellationError {
                guard self.generation == requestedGeneration else { return }
                self.state = self.snapshot == nil ? .stopped : .stale
                self.scanTask = nil
                self.drainPendingProviderRefreshes()
            } catch {
                guard self.generation == requestedGeneration else { return }
                self.state = .failed(L10n.errorDescription(error))
                self.scanTask = nil
                self.drainPendingProviderRefreshes()
            }
        }
    }

    func startAnalysis(provider: AgentStorageProvider) {
        guard !provider.isModelLibrary, !isScanning, !reanalyzingProviders.contains(provider) else { return }
        // Each map detail owns a provider job, including the first one. A paused
        // job must not prevent a different tool from getting its first dataset.
        cacheLoadTask?.cancel()
        cacheLoadTask = nil
        stoppedProviders.remove(provider)
        let requestedGeneration = providerGenerations[provider, default: 0] + 1
        providerGenerations[provider] = requestedGeneration
        reanalyzingProviders.insert(provider)
        refreshErrorsByProvider.removeValue(forKey: provider)
        progressByProvider[provider] = AgentStorageScanProgress(
            phase: .discoveringSources,
            provider: provider
        )
        let control = AgentScanControl()
        scanControls[provider] = control
        providerScanTasks[provider] = Task { [weak self] in
            guard let self else { return }
            do {
                let locations = await Task.detached(priority: .userInitiated) { [repository = self.locationRepository] in
                    repository.locations()
                }.value
                try Task.checkCancellation()
                var configuration = AgentStorageScanner.Configuration(homeDirectory: StorageReadScope.home,
                    additionalRoots: self.customRoots, includesDesktopData: true, providers: [provider],
                    maximumConcurrentProviders: 1, agentDataLocations: locations)
                configuration.control = control
                let report: @Sendable (AgentStorageScanProgress) -> Void = { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.providerGenerations[provider] == requestedGeneration,
                              self.reanalyzingProviders.contains(provider),
                              progress.provider == provider else { return }
                        self.progressByProvider[provider] = progress
                    }
                }
                var partial = try await self.scanAction(configuration, report)
                var replacing: Set<AgentStorageProvider> = [provider]
                let google: Set<AgentStorageProvider> = [.antigravity, .gemini]
                // Most single-provider refreshes have no hard links. Reconcile both
                // roots only if the other tool was already analyzed and the shared
                // allocation could have changed. A cancelled job must not publish.
                if google.contains(provider),
                   let previous = self.snapshot,
                   previous.sources.contains(where: { google.contains($0.provider) && $0.provider != provider }),
                   partial.containsLinkedGoogleFiles || previous.globalItems.contains(where: { $0.id == AgentStorageGlobalItem.googleSharedID }) {
                    try Task.checkCancellation()
                    var joint = AgentStorageScanner.Configuration(homeDirectory: configuration.homeDirectory,
                        additionalRoots: configuration.additionalRoots, providers: google,
                        maximumConcurrentProviders: 2, agentDataLocations: locations)
                    joint.control = control
                    partial = try await self.scanAction(joint, report)
                    replacing = google
                }
                guard !Task.isCancelled,
                      self.providerGenerations[provider] == requestedGeneration else { return }
                self.snapshot = Self.merging(previous: self.snapshot, partial: partial, replacing: replacing)
                self.snapshotRevision &+= 1
                self.incrementResultRevisions(for: replacing)
                self.refreshErrorsByProvider.removeValue(forKey: provider)
                self.state = .ready
                self.finishProviderAnalysis(provider, generation: requestedGeneration)
                if let snapshot = self.snapshot {
                    await self.persistSnapshot(snapshot)
                }
            } catch is CancellationError {
                self.finishProviderAnalysis(provider, generation: requestedGeneration)
            } catch {
                guard self.providerGenerations[provider] == requestedGeneration,
                      self.reanalyzingProviders.contains(provider) else { return }
                self.finishProviderAnalysis(provider, generation: requestedGeneration)
                let message = L10n.errorDescription(error)
                self.refreshErrorsByProvider[provider] = message
                self.state = .failed(message)
            }
        }
    }

    func refreshAfterCleanup(providers: Set<AgentStorageProvider>) {
        for provider in providers {
            if reanalyzingProviders.contains(provider) {
                scanControls.removeValue(forKey: provider)?.cancel()
                pausedProviders.remove(provider)
            }
            providerScanTasks[provider]?.cancel()
            providerScanTasks.removeValue(forKey: provider)
            providerGenerations[provider, default: 0] += 1
            reanalyzingProviders.remove(provider)
            progressByProvider.removeValue(forKey: provider)
            refreshErrorsByProvider.removeValue(forKey: provider)
        }
        pendingProviderRefreshes.formUnion(providers)
        drainPendingProviderRefreshes()
    }

    func isAnalyzing(_ provider: AgentStorageProvider) -> Bool {
        isScanning || reanalyzingProviders.contains(provider)
    }

    func stop() {
        cancelProviderAnalyses()
        generation += 1
        let stoppedGeneration = generation
        let stoppedTask = scanTask
        scanTask?.cancel()
        state = snapshot == nil ? .stopped : .stale
        Task { [weak self] in
            await stoppedTask?.value
            guard let self, self.generation == stoppedGeneration else { return }
            self.scanTask = nil
            self.drainPendingProviderRefreshes()
        }
    }

    private func accept(_ candidate: AgentStorageScanProgress, for requestedGeneration: Int) {
        guard generation == requestedGeneration else { return }
        if let provider = candidate.provider {
            if let current = progressByProvider[provider] {
                guard candidate.phase.rawValue >= current.phase.rawValue else { return }
                if candidate.phase == current.phase,
                   candidate.completedCount < current.completedCount {
                    return
                }
            }
            progressByProvider[provider] = candidate
            progress = aggregateProgress(fallback: candidate)
            return
        }
        if progress.provider != nil {
            progress = candidate
            return
        }
        guard candidate.phase.rawValue >= progress.phase.rawValue else { return }
        if candidate.phase == progress.phase,
           candidate.completedCount < progress.completedCount {
            return
        }
        progress = candidate
    }

    private func aggregateProgress(
        fallback: AgentStorageScanProgress
    ) -> AgentStorageScanProgress {
        progressByProvider.values.min { lhs, rhs in
            if lhs.phase != rhs.phase { return lhs.phase.rawValue < rhs.phase.rawValue }
            return progressFraction(lhs) < progressFraction(rhs)
        } ?? fallback
    }

    private func progressFraction(_ value: AgentStorageScanProgress) -> Double {
        guard let total = value.totalCount, total > 0 else {
            return value.completedCount > 0 ? 0.5 : 0
        }
        return min(1, Double(value.completedCount) / Double(total))
    }

    func addCustomRoot(_ url: URL) {
        addCustomRoot(url, recognized: AgentStoragePreferences.recognizedProvider(at: url) != nil)
    }

    func addCustomRoot(_ url: URL, recognized: Bool) {
        guard recognized else {
            customRootError = L10n.text("未找到可识别的本地对话来源")
            return
        }
        customRootError = nil
        AgentStoragePreferences.add(url, defaults: defaults)
        invalidateCachedResults()
        NotificationCenter.default.post(
            name: .agentDataLocationsDidChange,
            object: locationRepository
        )
    }

    func removeCustomRoot(_ url: URL) {
        customRootError = nil
        AgentStoragePreferences.remove(url, defaults: defaults)
        invalidateCachedResults()
        NotificationCenter.default.post(
            name: .agentDataLocationsDidChange,
            object: locationRepository
        )
    }

    func invalidateCachedResults() {
        cancelProviderAnalyses()
        generation += 1
        scanTask?.cancel()
        snapshot = nil
        snapshotRevision &+= 1
        incrementResultRevisions(for: Set(resultRevisionsByProvider.keys))
        progress = AgentStorageScanProgress(phase: .discoveringSources)
        progressByProvider = [:]
        stoppedProviders = []
        refreshErrorsByProvider = [:]
        pendingProviderRefreshes = []
        state = .idle
        cacheLoadTask?.cancel()
        cacheLoadTask = nil
        cacheRevision &+= 1
        let revision = cacheRevision
        let cacheWriter = snapshotCacheWriter
        let cacheURL = self.cacheURL
        Task { await cacheWriter.remove(at: cacheURL, revision: revision) }
    }

    func prepareForSleep() async {
        cancelProviderAnalyses()
        guard isScanning else { return }
        stop()
        await scanTask?.value
        scanTask = nil
    }

    private func finishProviderAnalysis(_ provider: AgentStorageProvider, generation: Int) {
        guard providerGenerations[provider] == generation else { return }
        scanControls.removeValue(forKey: provider)
        pausedProviders.remove(provider)
        reanalyzingProviders.remove(provider)
        progressByProvider.removeValue(forKey: provider)
        providerScanTasks.removeValue(forKey: provider)
    }

    private func cancelProviderAnalyses() {
        for task in providerScanTasks.values { task.cancel() }
        for control in scanControls.values { control.cancel() }
        scanControls = [:]
        pausedProviders = []
        activeProviders = []
        providerScanTasks = [:]
        reanalyzingProviders = []
        providerGenerations = providerGenerations.mapValues { $0 + 1 }
    }

    private func drainPendingProviderRefreshes() {
        guard !isScanning, scanTask == nil, !pendingProviderRefreshes.isEmpty else { return }
        let providers = pendingProviderRefreshes
        pendingProviderRefreshes = []
        for provider in providers.sorted(by: { $0.rawValue < $1.rawValue }) {
            startAnalysis(provider: provider)
        }
    }

    private func incrementResultRevisions(for providers: Set<AgentStorageProvider>) {
        for provider in providers {
            resultRevisionsByProvider[provider, default: 0] &+= 1
        }
    }

    private static func merging(
        previous: AgentStorageSnapshot?,
        partial: AgentStorageSnapshot,
        replacing: Set<AgentStorageProvider>
    ) -> AgentStorageSnapshot {
        guard let previous else { return partial }
        let joint = replacing.contains(.antigravity) && replacing.contains(.gemini)
        func replaced(_ item: AgentStorageGlobalItem) -> Bool {
            if let provider = item.provider { return replacing.contains(provider) }
            return joint && item.id == AgentStorageGlobalItem.googleSharedID
        }
        let families = previous.families.filter { !replacing.contains($0.provider) } + partial.families
        let globalItems = previous.globalItems.filter { !replaced($0) } + partial.globalItems
        let unattributedItems = previous.unattributedItems.filter { !replacing.contains($0.provider) } + partial.unattributedItems
        let providers = previous.providers.filter { !replacing.contains($0.provider) } + partial.providers
        let sources = previous.sources.filter { !replacing.contains($0.provider) } + partial.sources
        let datasets = previous.providerDatasets.filter { !replacing.contains($0.provider) }
            + partial.providerDatasets.filter { replacing.contains($0.provider) }
        let attributions = previous.databaseAttributions.filter { !replacing.contains($0.provider) } + partial.databaseAttributions
        let diagnostics = previous.diagnostics.filter { !replacing.contains($0.provider) } + partial.diagnostics
        let shared = globalItems.filter { $0.category == .crossAgentShared }.reduce(UInt64(0)) { addingClamped($0, $1.allocatedBytes) }
        let measuredBytes = providers.reduce(shared) { addingClamped($0, $1.exclusiveBytes) }
        let coverage = AgentStorageCoverage(
            measuredBytes: measuredBytes,
            classifiedBytes: measuredBytes,
            measuredEntryCount: previous.coverage.measuredEntryCount,
            skippedEntryCount: previous.coverage.skippedEntryCount,
            unstableEntryCount: previous.coverage.unstableEntryCount,
            overflowed: previous.coverage.overflowed,
            reconciliationDelta: 0,
            isComplete: previous.coverage.isComplete && partial.coverage.isComplete
        )
        return AgentStorageSnapshot(
            scannedAt: partial.scannedAt,
            families: families,
            globalItems: globalItems,
            unattributedItems: unattributedItems,
            providers: providers.sorted { $0.provider.rawValue < $1.provider.rawValue },
            sources: sources.sorted { $0.id < $1.id },
            coverage: coverage,
            crossAgentSharedBytes: shared,
            containsLinkedGoogleFiles: partial.containsLinkedGoogleFiles || (!joint && previous.containsLinkedGoogleFiles),
            providerDatasets: datasets.sorted { $0.provider.rawValue < $1.provider.rawValue },
            databaseAttributions: attributions,
            diagnostics: diagnostics
        )
    }

    nonisolated private static func addingClamped(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let result = lhs.addingReportingOverflow(rhs)
        return result.overflow ? .max : result.partialValue
    }

    func resumeAfterWake() {
        // Resuming may only show the cache left by the interrupted scan.
    }

    func prepareForTermination() async {
        cancelProviderAnalyses()
        generation += 1
        pendingProviderRefreshes = []
        cacheLoadTask?.cancel()
        cacheLoadTask = nil
        scanTask?.cancel()
        await scanTask?.value
        scanTask = nil
    }

    nonisolated static var defaultCacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "FindDiskKiller", directoryHint: .isDirectory)
            .appending(path: "agent-storage-v6.json", directoryHint: .notDirectory)
    }

    nonisolated private static func loadSnapshot(from url: URL?) async -> AgentStorageSnapshot? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AgentStorageSnapshot.self, from: data)
    }

    private func persistSnapshot(_ snapshot: AgentStorageSnapshot) async {
        cacheRevision &+= 1
        await snapshotCacheWriter.save(
            snapshot,
            to: cacheURL,
            revision: cacheRevision
        )
    }
}

enum AgentStoragePreferences {
    // Retained only so older defaults can be ignored and covered by migration tests.
    static let autoScanKey = "agentStorageAutoScan"
    static let analysisConsentKey = "agentStorageAnalysisConsent"
    static let hidePrivateDetailsKey = "agentStorageHidePrivateDetails"
    static let mockTitlesKey = "agentStorageMockTitles"
    private static let customRootsKey = "agentStorageCustomRoots"

    static func customRoots(defaults: UserDefaults = .standard) -> [URL] {
        let paths = defaults.stringArray(forKey: customRootsKey) ?? []
        return paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static func add(_ url: URL, defaults: UserDefaults = .standard) {
        let path = url.standardizedFileURL.path
        var paths = defaults.stringArray(forKey: customRootsKey) ?? []
        guard !paths.contains(path) else { return }
        paths.append(path)
        defaults.set(paths.sorted(), forKey: customRootsKey)
    }

    static func remove(_ url: URL, defaults: UserDefaults = .standard) {
        let path = url.standardizedFileURL.path
        let paths = (defaults.stringArray(forKey: customRootsKey) ?? []).filter { $0 != path }
        defaults.set(paths, forKey: customRootsKey)
    }

    static func recognizedProvider(at url: URL) -> AgentStorageProvider? {
        AgentDataLocationDiscovery.recognizedProvider(at: url)
    }
}

enum AgentStorageMockTitleCatalog {
    private static let chatTitles = [
        "Refine Storage Dashboard",
        "Fix Session Indexing",
        "Improve Search Responsiveness",
        "Review Cleanup Workflow",
        "Tune Background Scanning",
        "Simplify Settings Navigation",
        "Audit Data Attribution",
        "Harden Cache Invalidation",
        "Design Provider Overview",
        "Investigate Disk Usage",
        "Update Activity Timeline",
        "Reduce Memory Overhead",
        "Verify File Ownership",
        "Improve Error Recovery",
        "Refactor Workspace Discovery",
        "Polish Detail Inspector",
        "Add Trace Diagnostics",
        "Consolidate Shared Storage",
        "Validate Archive Filters",
        "Optimize History Queries",
        "Review Localization Coverage",
        "Stabilize Refresh Scheduling",
        "Map Session Artifacts",
        "Improve Empty States",
        "Test Cleanup Safety",
        "Clarify Runtime Status",
        "Streamline Batch Actions",
        "Inspect Database Records",
        "Refine Table Sorting",
        "Prepare Release Checks",
        "Unify Provider Metadata",
        "Measure Scan Performance"
    ]

    private static let subagentTitles = [
        "Inspect Implementation",
        "Audit Existing Tests",
        "Trace Data Flow",
        "Compare Provider Behavior",
        "Validate Edge Cases",
        "Review Error Paths",
        "Measure Runtime Cost",
        "Check Accessibility",
        "Document Findings",
        "Prototype Safer Flow",
        "Verify File Identity",
        "Confirm Cleanup Scope",
        "Reproduce the Failure",
        "Simplify the Helper",
        "Test Cancellation",
        "Review the Final Diff"
    ]

    static func title(
        provider: AgentStorageProvider,
        nativeID: String,
        isSubagent: Bool
    ) -> String {
        let role = isSubagent ? "subagent" : "chat"
        let source = "\(provider.rawValue)|\(role)|\(nativeID)"
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in source.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        let titles = isSubagent ? subagentTitles : chatTitles
        return L10n.text(titles[Int(hash % UInt64(titles.count))], language: .english)
    }
}
