import CFindDiskKiller
import Darwin
import Foundation

public actor StorageAnalyzer {
    public typealias ProgressHandler = @Sendable (StorageScanProgress) -> Void
    typealias SourceStartHook = @Sendable (StorageSourceID) -> Void
    typealias RootStartHook = @Sendable (StorageSourceID, String) -> Void
    typealias VolumeProvider = @Sendable () -> [VolumeInfo]

    static let rootWorkerCountPerSource = 2

    private let session: StorageAnalysisSession?
    private let configuration: StorageScanConfiguration
    private let fileManager: FileManager
    private let sourceStartHook: SourceStartHook?
    private let rootStartHook: RootStartHook?
    private let volumeProvider: VolumeProvider

    public init(
        configuration: StorageScanConfiguration = .init(),
        fileManager: FileManager = .default,
        session: StorageAnalysisSession? = nil
    ) {
        self.session = session
        self.configuration = configuration
        self.fileManager = fileManager
        sourceStartHook = nil
        rootStartHook = nil
        volumeProvider = Self.collectMountedVolumes
    }

    init(
        configuration: StorageScanConfiguration,
        fileManager: FileManager = .default,
        sourceStartHook: @escaping SourceStartHook,
        rootStartHook: RootStartHook? = nil,
        volumeProvider: @escaping VolumeProvider = StorageAnalyzer.collectMountedVolumes
    ) {
        session = nil
        self.configuration = configuration
        self.fileManager = fileManager
        self.sourceStartHook = sourceStartHook
        self.rootStartHook = rootStartHook
        self.volumeProvider = volumeProvider
    }

    public func detect(
        progress: (@Sendable (StorageSourceCandidate) -> Void)? = nil
    ) -> [StorageSourceCandidate] {
        StorageSourceCatalog.detect(
            configuration: configuration,
            fileManager: fileManager,
            progress: progress
        )
    }

    public func scan(force: Bool = false, progress: ProgressHandler? = nil) async throws -> StorageAnalysisSnapshot {
        progress?(StorageScanProgress(phase: .discovering))
        let detected = detect()
        let candidates = await session?.candidatesForRefresh(detected) ?? detected
        let measured = candidates.filter { !$0.roots.isEmpty }
        var reused = await session?.prepareReuse(measured, force: force) ?? [:]
        for (id, output) in reused {
            for index in output.indexes {
                try Task.checkCancellation()
                if !(await index.matches()) {
                    reused.removeValue(forKey: id)
                    break
                }
            }
        }
        await session?.recordReuse(Set(reused.keys))
        return try await scan(candidates: measured, reused: reused, progress: progress)
    }

    public func scan(
        sourceID: StorageSourceID,
        progress: ProgressHandler? = nil
    ) async throws -> StorageAnalysisSnapshot {
        progress?(StorageScanProgress(phase: .discovering, sourceID: sourceID))
        let detected = detect()
        // A session must establish one physical ledger before replacing a source.
        // This also handles the first refresh after loading a persisted UI snapshot.
        let needsBaseline = await session?.isEmpty == true
        var refreshCandidates = await session?.candidatesForRefresh(detected) ?? detected
        if !refreshCandidates.contains(where: { $0.id == sourceID }),
           let descriptor = StorageSourceCatalog.descriptor(for: sourceID) {
            refreshCandidates.append(StorageSourceCandidate(descriptor: descriptor, roots: []))
        }
        let relatedIDs = await session?.relatedSourceIDs(to: sourceID, detected: refreshCandidates) ?? [sourceID]
        let candidates = needsBaseline ? refreshCandidates.filter { !$0.roots.isEmpty || $0.id == sourceID }
            : refreshCandidates.filter { relatedIDs.contains($0.id) }
        return try await scan(
            candidates: candidates,
            allLocations: refreshCandidates,
            refreshedSourceID: needsBaseline ? nil : sourceID,
            invalidatedSourceIDs: relatedIDs,
            progress: progress
        )
    }

    private func scan(
        candidates: [StorageSourceCandidate],
        allLocations: [StorageSourceCandidate]? = nil,
        reused: [StorageSourceID: StorageSourceScanOutput] = [:],
        refreshedSourceID: StorageSourceID? = nil,
        invalidatedSourceIDs: Set<StorageSourceID> = [],
        progress: ProgressHandler?
    ) async throws -> StorageAnalysisSnapshot {
        try Task.checkCancellation()
        let mountedVolumes = volumeProvider()
        let progressAccumulator = StorageScanProgressAccumulator(
            totalSourceCount: candidates.count,
            mountedVolumes: mountedVolumes,
            progress: progress
        )
        async let providerInventories = inspectProviderInventories(for: candidates)
        for output in reused.values {
            progressAccumulator.sourceFinished(output.sourceID, processedEntryCount: output.processedEntryCount,
                processedBytes: output.processedBytes, sourceVolumeBytes: output.volumeBytes)
        }
        let measured = try await scanCandidates(
            candidates.filter { reused[$0.id] == nil },
            agentPaths: Set((allLocations ?? candidates).filter { Self.isAgentStorageSource($0.id) }
                .flatMap(\.roots).map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path }),
            // Every discovered source should enter the scan immediately. The
            // cooperative runtime still controls execution. Production callers
            // can cap disk-heavy workers without changing the deterministic
            // unbounded default used by injected test analyzers.
            maximumConcurrentSources: configuration.maximumConcurrentSources ?? candidates.count,
            agentRootsAggregationOnly: configuration.agentRootsAggregationOnly,
            packageManagerRootsAggregationOnly: configuration.packageManagerRootsAggregationOnly,
            mountedVolumes: mountedVolumes,
            progress: progressAccumulator,
            sourceStartHook: sourceStartHook,
            rootStartHook: rootStartHook
        )
        let outputs = measured + Array(reused.values)
        let inventories = await providerInventories
        let retained = try await session?.commit(
            candidates: candidates, outputs: outputs, inventories: inventories,
            refreshedSourceIDs: refreshedSourceID.map { invalidatedSourceIDs.union([$0]) }
        )
        let accountingCandidates = retained?.candidates ?? candidates
        let merged = try merge(outputs: retained?.outputs ?? outputs, orderedBy: accountingCandidates)

        try Task.checkCancellation()
        progress?(StorageScanProgress(
            phase: .reconciling,
            sequence: progressAccumulator.nextSequence(),
            completedSourceCount: candidates.count,
            totalSourceCount: candidates.count,
            processedEntryCount: merged.processedEntryCount,
            processedBytes: merged.processedBytes,
            volumes: progressAccumulator.currentVolumes()
        ))
        let snapshot = try reconcile(
            audits: (retained?.outputs ?? outputs).reduce(into: [:]) { $0.merge($1.audits) { first, _ in first } },
            candidates: accountingCandidates,
            ledger: merged,
            skippedBySource: merged.skippedBySource,
            mountedVolumes: volumeProvider(),
            providerInventories: retained?.inventories ?? inventories,
            sessionID: retained?.sessionID,
            sessionRevision: retained?.revision
        )
        progress?(StorageScanProgress(
            phase: .finished,
            sequence: progressAccumulator.nextSequence(),
            sourceID: refreshedSourceID,
            completedSourceCount: candidates.count,
            totalSourceCount: candidates.count,
            processedEntryCount: snapshot.measuredEntryCount,
            processedBytes: snapshot.totalAllocatedBytes,
            sourceProcessedEntryCount: refreshedSourceID.flatMap { snapshot.result(for: $0)?.entryCount } ?? 0,
            sourceProcessedBytes: refreshedSourceID.flatMap { snapshot.result(for: $0)?.allocatedBytes } ?? 0,
            sourceCompleted: refreshedSourceID != nil,
            volumes: snapshot.volumes
        ))
        return snapshot
    }

    private func inspectProviderInventories(
        for candidates: [StorageSourceCandidate]
    ) async -> [StorageSourceID: DockerStorageInventory] {
        guard configuration.providerInventoryEnabled else { return [:] }
        async let dockerInventory: DockerStorageInventory? = candidates.contains(where: { $0.id == .docker })
            ? await DockerStorageInspector().inspect()
            : nil
        async let podmanInventory: DockerStorageInventory? = candidates.contains(where: { $0.id == .podman })
            ? await PodmanStorageInspector().inspect()
            : nil
        var result: [StorageSourceID: DockerStorageInventory] = [:]
        if let inventory = await dockerInventory { result[.docker] = inventory }
        if let inventory = await podmanInventory { result[.podman] = inventory }
        return result
    }

    private func scanCandidates(
        _ candidates: [StorageSourceCandidate],
        agentPaths: Set<String>,
        maximumConcurrentSources: Int,
        agentRootsAggregationOnly: Bool,
        packageManagerRootsAggregationOnly: Bool,
        mountedVolumes: [VolumeInfo],
        progress: StorageScanProgressAccumulator,
        sourceStartHook: SourceStartHook?,
        rootStartHook: RootStartHook?
    ) async throws -> [StorageSourceScanOutput] {
        guard !candidates.isEmpty else { return [] }
        let budget = configuration.maximumConcurrentSources == nil ? nil : StorageReadBudget.shared
        return try await withThrowingTaskGroup(of: StorageSourceScanOutput.self) { group in
            var iterator = candidates.makeIterator()
            let workerCount = min(maximumConcurrentSources, candidates.count)
            for _ in 0..<workerCount {
                if let candidate = iterator.next() {
                    group.addTask {
                        try await Self.scanCandidate(
                            candidate,
                            agentPaths: agentPaths,
                            budget: budget,
                            mountedVolumes: mountedVolumes,
                            agentRootsAggregationOnly: agentRootsAggregationOnly,
                            packageManagerRootsAggregationOnly: packageManagerRootsAggregationOnly,
                            progress: progress,
                            sourceStartHook: sourceStartHook,
                            rootStartHook: rootStartHook
                        )
                    }
                }
            }

            var outputs: [StorageSourceScanOutput] = []
            outputs.reserveCapacity(candidates.count)
            while let output = try await group.next() {
                outputs.append(output)
                if let candidate = iterator.next() {
                    group.addTask {
                        try await Self.scanCandidate(
                            candidate,
                            agentPaths: agentPaths,
                            budget: budget,
                            mountedVolumes: mountedVolumes,
                            agentRootsAggregationOnly: agentRootsAggregationOnly,
                            packageManagerRootsAggregationOnly: packageManagerRootsAggregationOnly,
                            progress: progress,
                            sourceStartHook: sourceStartHook,
                            rootStartHook: rootStartHook
                        )
                    }
                }
            }
            return outputs
        }
    }

    private nonisolated static func scanCandidate(
        _ candidate: StorageSourceCandidate,
        agentPaths: Set<String>,
        budget: StorageReadBudget?,
        mountedVolumes: [VolumeInfo],
        agentRootsAggregationOnly: Bool,
        packageManagerRootsAggregationOnly: Bool,
        progress: StorageScanProgressAccumulator,
        sourceStartHook: SourceStartHook?,
        rootStartHook: RootStartHook?
    ) async throws -> StorageSourceScanOutput {
        try Task.checkCancellation()
        sourceStartHook?(candidate.id)
        let roots = candidate.roots.sorted { lhs, rhs in
            let lhsDepth = lhs.path.split(separator: "/").count
            let rhsDepth = rhs.path.split(separator: "/").count
            if lhsDepth != rhsDepth { return lhsDepth > rhsDepth }
            return lhs.path < rhs.path
        }
        progress.sourceStarted(candidate.id, totalWorkCount: roots.count)
        // Resolve symlinks once per root before sharing paths with the workers.
        // This removes repeated filesystem queries from descendant exclusion.
        var resolvedRootPaths: [String: String] = [:]
        resolvedRootPaths.reserveCapacity(roots.count)
        for root in roots {
            try Task.checkCancellation()
            resolvedRootPaths[root.id] = URL(fileURLWithPath: root.path, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
        }
        let canonicalRootPaths = resolvedRootPaths
        let exclusionPaths = isAgentStorageSource(candidate.id) ? agentPaths : Set(canonicalRootPaths.values)
        let rootOutputs = try await withThrowingTaskGroup(of: StorageRootScanOutput.self) { group in
            var iterator = Array(roots.enumerated()).makeIterator()
            let workerCount = min(rootWorkerCountPerSource, roots.count)
            for _ in 0..<workerCount {
                if let work = iterator.next() {
                    group.addTask {
                        try await scanRoot(
                            budget: budget,
                            candidate: candidate,
                            root: work.element,
                            rootOffset: work.offset,
                            totalRootCount: roots.count,
                            resolvedRootPaths: canonicalRootPaths,
                            exclusionPaths: exclusionPaths,
                            mountedVolumes: mountedVolumes,
                            agentRootsAggregationOnly: agentRootsAggregationOnly,
                            packageManagerRootsAggregationOnly: packageManagerRootsAggregationOnly,
                            progress: progress,
                            rootStartHook: rootStartHook
                        )
                    }
                }
            }

            var outputs: [StorageRootScanOutput] = []
            outputs.reserveCapacity(roots.count)
            while let output = try await group.next() {
                outputs.append(output)
                if let work = iterator.next() {
                    group.addTask {
                        try await scanRoot(
                            budget: budget,
                            candidate: candidate,
                            root: work.element,
                            rootOffset: work.offset,
                            totalRootCount: roots.count,
                            resolvedRootPaths: canonicalRootPaths,
                            exclusionPaths: exclusionPaths,
                            mountedVolumes: mountedVolumes,
                            agentRootsAggregationOnly: agentRootsAggregationOnly,
                            packageManagerRootsAggregationOnly: packageManagerRootsAggregationOnly,
                            progress: progress,
                            rootStartHook: rootStartHook
                        )
                    }
                }
            }
            return outputs
        }

        var ledger: [StoragePhysicalIdentity: StorageLedgerEntry] = [:]
        var processedBytes: UInt64 = 0
        var processedBytesByVolume: [String: UInt64] = [:]
        var skippedRootCount = 0
        if rootOutputs.count == 1 { ledger = rootOutputs[0].ledger }
        else { ledger.reserveCapacity(rootOutputs.reduce(0) { $0 + $1.ledger.count }) }
        for output in rootOutputs.sorted(by: { $0.rootOffset < $1.rootOffset }) {
            skippedRootCount += output.skippedRootCount
            if rootOutputs.count == 1 {
                for entry in ledger.values {
                    processedBytes = processedBytes.addingClamped(entry.allocatedBytes)
                    if let id = entry.volumeID {
                        processedBytesByVolume[id] = processedBytesByVolume[id, default: 0].addingClamped(entry.allocatedBytes)
                    }
                }
                break
            }
            for (identity, entry) in output.ledger {
                if ledger.count.isMultiple(of: 512) { try Task.checkCancellation() }
                if var existing = ledger[identity] {
                    existing.include(entry.first.value)
                    for claim in entry.extra { existing.include(claim) }
                    ledger[identity] = existing
                } else {
                    ledger[identity] = entry
                    processedBytes = processedBytes.addingClamped(entry.allocatedBytes)
                    if let volumeID = entry.volumeID {
                        processedBytesByVolume[volumeID, default: 0] =
                            processedBytesByVolume[volumeID, default: 0]
                                .addingClamped(entry.allocatedBytes)
                    }
                }
            }
        }
        progress.sourceFinished(
            candidate.id,
            processedEntryCount: ledger.count,
            processedBytes: processedBytes,
            sourceVolumeBytes: processedBytesByVolume
        )
        let audits = Dictionary(uniqueKeysWithValues: rootOutputs.compactMap { output in
            output.audit.map { (roots[output.rootOffset].id, $0) }
        })
        return StorageSourceScanOutput(
            indexes: rootOutputs.map(\.inventory),
            volumeBytes: processedBytesByVolume,
            audits: audits,
            sourceID: candidate.id,
            ledger: ledger,
            skippedRootCount: skippedRootCount,
            processedEntryCount: ledger.count,
            processedBytes: processedBytes
        )
    }

    private nonisolated static func scanRoot(
        budget: StorageReadBudget?,
        candidate: StorageSourceCandidate,
        root: StorageSourceRoot,
        rootOffset: Int,
        totalRootCount: Int,
        resolvedRootPaths: [String: String],
        exclusionPaths: Set<String>,
        mountedVolumes: [VolumeInfo],
        agentRootsAggregationOnly: Bool,
        packageManagerRootsAggregationOnly: Bool,
        progress: StorageScanProgressAccumulator,
        rootStartHook: RootStartHook?
    ) async throws -> StorageRootScanOutput {
        try Task.checkCancellation()
        let resolved = resolvedRootPaths[root.id] ?? root.path
        let volume = VolumePathResolver.bestMatch(for: resolved, in: mountedVolumes)
        let group = volume?.physicalDiskBSDNames.sorted().first ?? volume?.id ?? "unknown"
        let limit = volume?.mountPath == "/" && volume?.isRemovable != true ? 2 : 1
        await budget?.acquire(group, limit: limit)
        defer { if let budget { Task { await budget.release(group) } } }
        try Task.checkCancellation()
        rootStartHook?(candidate.id, root.id)
        var inventory = StorageValidationIndex()
        var audit: StorageCacheAudit? = candidate.descriptor.cleanupCapability == .verifiedFiles
            && root.defaultRisk == .rebuildableCache && !root.isProtected ? StorageCacheAudit() : nil
        var ledger: [StoragePhysicalIdentity: StorageLedgerEntry] = [:]
        var processedEntries = 0
        var processedBytes: UInt64 = 0
        var processedBytesByVolume: [String: UInt64] = [:]
        var skippedEntries = 0
        let resolvedRootPath = resolvedRootPaths[root.id]
            ?? URL(fileURLWithPath: root.path, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
        progress.sourceProgress(
            candidate.id,
            workID: root.id,
            processedEntryCount: 0,
            processedBytes: 0,
            sourceVolumeBytes: [:],
            currentWork: root.displayName,
            currentWorkIndex: rootOffset + 1,
            totalWorkCount: totalRootCount
        )
        let excludedDescendantPaths = Set(exclusionPaths.compactMap { otherPath -> String? in
            guard otherPath.hasPrefix(resolvedRootPath.hasSuffix("/") ? resolvedRootPath : resolvedRootPath + "/") else {
                return nil
            }
            return String(otherPath.dropFirst(resolvedRootPath.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        })
        do {
            let aggregatesCategories = candidate.id == .go
                || candidate.id == .gradle || candidate.id == .androidSDK
                || candidate.id == .flutter || candidate.id == .cocoaPods
                || candidate.id == .homebrew || candidate.id == .rust
                || candidate.id == .toolCaches
                || (agentRootsAggregationOnly && Self.isAgentStorageSource(candidate.id))
                || (packageManagerRootsAggregationOnly
                    && Self.isHighCardinalityPackageManagerSource(candidate.id))
            try measure(
                root: root,
                resolvedRootPath: resolvedRootPath,
                excludedDescendantPaths: excludedDescendantPaths,
                skippedEntries: &skippedEntries,
                aggregateClassification: aggregatesCategories
                    ? StoragePathClassifier.classify(sourceID: root.sourceID, root: root, relativePath: "")
                    : nil,
                inventory: &inventory,
                audit: &audit,
                into: &ledger,
                processedEntries: &processedEntries,
                processedBytes: &processedBytes,
                processedBytesByVolume: &processedBytesByVolume,
                mountedVolumes: mountedVolumes,
                progress: progress,
                workID: root.id,
                currentWork: root.displayName,
                currentWorkIndex: rootOffset + 1,
                totalWorkCount: totalRootCount
            )
            progress.sourceProgress(
                candidate.id,
                workID: root.id,
                processedEntryCount: processedEntries,
                processedBytes: processedBytes,
                sourceVolumeBytes: processedBytesByVolume,
                currentWork: root.displayName,
                currentWorkIndex: rootOffset + 1,
                totalWorkCount: totalRootCount
            )
            return StorageRootScanOutput(
                rootOffset: rootOffset,
                inventory: inventory,
                audit: audit,
                ledger: ledger,
                skippedRootCount: skippedEntries,
                processedEntryCount: processedEntries
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return StorageRootScanOutput(
                rootOffset: rootOffset,
                inventory: inventory,
                audit: nil,
                ledger: ledger,
                skippedRootCount: skippedEntries + 1,
                processedEntryCount: processedEntries
            )
        }
    }

    private nonisolated static func isAgentStorageSource(_ sourceID: StorageSourceID) -> Bool {
        switch sourceID {
        case .codex, .claude, .openCode, .pi, .gemini, .antigravity, .ollama: true
        default: false
        }
    }

    private nonisolated static func isHighCardinalityPackageManagerSource(
        _ sourceID: StorageSourceID
    ) -> Bool {
        switch sourceID {
        case .npm, .pnpm, .bun: true
        default: false
        }
    }

    private nonisolated static func measure(
        root: StorageSourceRoot,
        resolvedRootPath: String,
        excludedDescendantPaths: Set<String>,
        skippedEntries: inout Int,
        aggregateClassification: StoragePathClassification?,
        inventory: inout StorageValidationIndex,
        audit: inout StorageCacheAudit?,
        into ledger: inout [StoragePhysicalIdentity: StorageLedgerEntry],
        processedEntries: inout Int,
        processedBytes: inout UInt64,
        processedBytesByVolume: inout [String: UInt64],
        mountedVolumes: [VolumeInfo],
        progress: StorageScanProgressAccumulator,
        workID: String,
        currentWork: String,
        currentWorkIndex: Int,
        totalWorkCount: Int
    ) throws {
        // Traverse the same canonical target used to derive exclusions, even if
        // the configured root symlink changes while this worker is queued.
        // Descendant symlinks remain ordinary measured entries and are not followed.
        let rootURL = URL(fileURLWithPath: resolvedRootPath, isDirectory: true)
        var volumeIDsByDevice: [UInt64: String] = [:]
        var interned: [StorageLedgerClaim: StorageClaimBox] = [:]
        let base = rootURL.path
        var info = stat()
        guard lstat(base, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let device = info.st_dev
        let projectScope = root.sourceID == .workspace || root.sourceID == .folders
        let fallback = projectScope ? StoragePathClassification(category: root.defaultCategory, risk: .protectedUserData, isProtected: true) : nil
        var stack: [(String, ino_t, StoragePathClassification?)] = []
        var visited = 0
        func accept(_ before: stat, _ relative: String, _ path: String, inherited: StoragePathClassification? = nil, component: String = "") throws {
            visited += 1
            if visited.isMultiple(of: 512) {
                processedEntries = ledger.count
                try Task.checkCancellation()
                progress.sourceProgress(root.sourceID, workID: workID, processedEntryCount: ledger.count,
                    processedBytes: processedBytes, sourceVolumeBytes: processedBytesByVolume, currentWork: currentWork,
                    currentWorkIndex: currentWorkIndex, totalWorkCount: totalWorkCount)
            }
            var purpose = inherited
            if before.st_mode & S_IFMT == S_IFDIR {
                // Resolve only when entering a candidate, never per file or by substring.
                if projectScope, purpose == nil {
                    if component.hasSuffix(".app") || component.hasSuffix(".framework") || component.hasSuffix(".photoslibrary") {
                        purpose = fallback
                    } else if StorageDirectoryKind.directories[component] != nil,
                              let evidence = StorageDirectoryIndex.evidence(component, parent: (path as NSString).deletingLastPathComponent,
                                                                           child: path, device: before.st_dev, inode: before.st_ino) {
                        purpose = StoragePathClassifier.project(evidence.tool)
                    }
                }
                stack.append((relative, before.st_ino, purpose))
            }
            inventory.record(before, path: path)
            audit?.record(before)
            recordEntry(before, path: path, relativePath: relative, root: root, measuredRootPath: base,
                        aggregateClassification: purpose ?? fallback ?? aggregateClassification, into: &ledger, processedBytes: &processedBytes,
                        processedBytesByVolume: &processedBytesByVolume, mountedVolumes: mountedVolumes,
                        interned: &interned, volumeIDsByDevice: &volumeIDsByDevice)
        }
        try accept(info, "", base)
        var ahead: [(String, StorageReadAhead, StoragePathClassification?)] = []
        while !stack.isEmpty || !ahead.isEmpty {
            try Task.checkCancellation()
            while ahead.count < 3, let (folder, inode, purpose) = stack.popLast() {
                let path = folder.isEmpty ? base : base + "/" + folder
                ahead.append((folder, StorageReadAhead(path: path, device: UInt64(device), inode: inode), purpose))
            }
            let (folder, read, purpose) = ahead.removeFirst()
            guard let reader = read.take() else { skippedEntries += 1; continue }
            defer { dm_storage_close(reader) }
            let prefix = folder.isEmpty ? "" : folder + "/"
            var name: UnsafePointer<CChar>?
            while true {
                let code = dm_storage_next(reader, &info, &name)
                if code == 0 { break }
                if code == -1 { skippedEntries += 1; break }
                guard code > 0, info.st_dev == device, let name else { skippedEntries += 1; continue }
                if aggregateClassification != nil, excludedDescendantPaths.isEmpty, info.st_mode & S_IFMT == S_IFREG {
                    try accept(info, "", base)
                } else {
                    guard let component = String(validatingCString: name) else { skippedEntries += 1; continue }
                    let relative = prefix + component
                    if excludedDescendantPaths.contains(relative) {
                        // The parent's directory stamp sees the boundary entry, even though
                        // the nested root owns the entry and validates its own contents.
                        inventory.record(info, path: "", descend: false)
                        continue
                    }
                    try accept(info, relative, base + "/" + relative, inherited: purpose, component: component)
                }
            }
        }
        processedEntries = ledger.count
    }

    private nonisolated static func recordEntry(
        _ before: stat,
        path: String,
        relativePath: String,
        root: StorageSourceRoot,
        measuredRootPath: String,
        aggregateClassification: StoragePathClassification?,
        into ledger: inout [StoragePhysicalIdentity: StorageLedgerEntry],
        processedBytes: inout UInt64,
        processedBytesByVolume: inout [String: UInt64],
        mountedVolumes: [VolumeInfo],
        interned: inout [StorageLedgerClaim: StorageClaimBox],
        volumeIDsByDevice: inout [UInt64: String]
    ) {
        let device = UInt64(before.st_dev)
        let volumeID: String?
        if let cached = volumeIDsByDevice[device] {
            volumeID = cached.isEmpty ? nil : cached
        } else {
            volumeID = VolumePathResolver.bestMatch(for: path, in: mountedVolumes)?.id
            volumeIDsByDevice[device] = volumeID ?? ""
        }
        let allocated = UInt64(max(0, before.st_blocks)).multipliedClamped(by: 512)
        let logical = UInt64(max(0, before.st_size))
        let classification = aggregateClassification ?? StoragePathClassifier.classify(
            sourceID: root.sourceID,
            root: root,
            relativePath: relativePath
        )
        let identity = StoragePhysicalIdentity(
            device: UInt64(before.st_dev),
            inode: UInt64(before.st_ino)
        )
        let claim = StorageLedgerClaim(
            sourceID: root.sourceID,
            rootID: root.id,
            rootPath: measuredRootPath,
            simulatorObjectIdentifier: simulatorObjectIdentifier(
                sourceID: root.sourceID,
                rootID: root.id,
                relativePath: relativePath
            ),
            modelAsset: StorageModelAsset.classify(root.sourceID, relative: relativePath, mode: before.st_mode),
            category: classification.category,
            risk: classification.risk,
            isProtected: classification.isProtected
        )
        if var entry = ledger[identity] {
            entry.include(claim)
            ledger[identity] = entry
        } else {
            let box: StorageClaimBox
            if let cached = interned[claim] { box = cached }
            else { box = StorageClaimBox(claim, volumeID: volumeID); interned[claim] = box }
            ledger[identity] = StorageLedgerEntry(
                first: box,
                modifiedAt: Date(timeIntervalSince1970: TimeInterval(before.st_mtimespec.tv_sec)),
                allocatedBytes: allocated,
                logicalBytes: logical
            )
            processedBytes = processedBytes.addingClamped(allocated)
            if let volumeID {
                processedBytesByVolume[volumeID, default: 0] =
                    processedBytesByVolume[volumeID, default: 0].addingClamped(allocated)
            }
        }
    }

    private nonisolated static func simulatorObjectIdentifier(
        sourceID: StorageSourceID,
        rootID: String,
        relativePath: String
    ) -> String? {
        guard sourceID == .simulators,
              rootID.hasSuffix(".devices") || rootID.contains("runtime") else {
            return nil
        }
        return relativePath.split(separator: "/").first.map(String.init)
    }

    private func reconcile(
        audits: [String: StorageCacheAudit],
        candidates: [StorageSourceCandidate],
        ledger: StorageMergedScanOutput,
        skippedBySource: [StorageSourceID: Int],
        mountedVolumes: [VolumeInfo],
        providerInventories: [StorageSourceID: DockerStorageInventory],
        sessionID: UUID?,
        sessionRevision: UInt64?
    ) throws -> StorageAnalysisSnapshot {
        var aggregates: [StorageComponentKey: StorageComponentAccumulator] = [:]
        var simulatorObjects: [SimulatorObjectKey: StorageObjectAccumulator] = [:]
        var volumeUsage: [String: [StorageSourceID: UInt64]] = [:]
        var conflictsByVolume: [String: UInt64] = [:]
        var conflictBytes: UInt64 = 0
        let rootsByID = Dictionary(candidates.flatMap(\.roots).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Explicit read-only scope always wins over a nested executable target.
        let protectedFolders = configuration.protectedFolderPaths + (candidates.first { $0.id == .folders }?.roots.map(\.path) ?? [])
        var blockedCleanupRootIDs = Set(rootsByID.values.compactMap { root in
            protectedFolders.contains { folder in
                VolumePathResolver.contains(path: root.path, in: folder)
                    || VolumePathResolver.contains(path: folder, in: root.path)
            } ? root.id : nil
        })

        try ledger.forEachEntry { entry in
            let winner: StorageLedgerClaim?
            if entry.extra.isEmpty { winner = entry.first.value }
            else {
                let claims = [entry.first.value] + entry.extra
                let roots = Set(claims.map(\.rootID))
                if roots.count > 1 { blockedCleanupRootIDs.formUnion(roots) }
                winner = StorageClaimArbitrator.winner(for: claims)
            }
            guard let claim = winner else {
                conflictBytes = conflictBytes.addingClamped(entry.allocatedBytes)
                if let id = entry.volumeID {
                    conflictsByVolume[id] = conflictsByVolume[id, default: 0].addingClamped(entry.allocatedBytes)
                }
                return
            }
            let volumeID = entry.volumeID
            if let volumeID {
                volumeUsage[volumeID, default: [:]][claim.sourceID, default: 0] =
                    volumeUsage[volumeID, default: [:]][claim.sourceID, default: 0]
                        .addingClamped(entry.allocatedBytes)
            }
            let key = StorageComponentKey(
                sourceID: claim.sourceID,
                rootID: claim.rootID,
                modelAsset: claim.modelAsset,
                category: claim.category,
                risk: claim.risk,
                isProtected: claim.isProtected
            )
            var aggregate = aggregates[key] ?? StorageComponentAccumulator(
                rootDisplayName: rootsByID[claim.rootID]?.displayName ?? claim.category
            )
            aggregate.allocatedBytes = aggregate.allocatedBytes.addingClamped(entry.allocatedBytes)
            aggregate.logicalBytes = aggregate.logicalBytes.addingClamped(entry.logicalBytes)
            aggregate.entryCount += 1
            if aggregate.newestModificationDate == nil
                || entry.modifiedAt > aggregate.newestModificationDate! {
                aggregate.newestModificationDate = entry.modifiedAt
            }
            aggregates[key] = aggregate

            if claim.sourceID == .simulators,
               claim.rootID.hasSuffix(".devices") || claim.rootID.contains("runtime"),
               let objectIdentifier = claim.simulatorObjectIdentifier {
                let objectKey = SimulatorObjectKey(
                    rootID: claim.rootID,
                    identifier: objectIdentifier
                )
                var object = simulatorObjects[objectKey] ?? StorageObjectAccumulator()
                object.allocatedBytes = object.allocatedBytes.addingClamped(entry.allocatedBytes)
                object.logicalBytes = object.logicalBytes.addingClamped(entry.logicalBytes)
                object.entryCount += 1
                object.risk = max(object.risk, claim.risk)
                object.isProtected = object.isProtected || claim.isProtected
                simulatorObjects[objectKey] = object
            }
        }

        let componentsBySource = Dictionary(grouping: aggregates, by: { $0.key.sourceID })
        let results = candidates.map { candidate in
            let componentPairs = (componentsBySource[candidate.id] ?? [])
                .sorted { lhs, rhs in
                    if lhs.value.allocatedBytes != rhs.value.allocatedBytes {
                        return lhs.value.allocatedBytes > rhs.value.allocatedBytes
                    }
                    return lhs.key.category < rhs.key.category
                }
            let components = componentPairs.map { key, value in
                let root = rootsByID[key.rootID]
                return StorageComponent(
                    id: "\(key.sourceID.rawValue).\(key.rootID).\(key.category)" + (key.modelAsset.map { ".\($0.kind.rawValue).\($0.relativePath)" } ?? ""),
                    modelAsset: key.modelAsset,
                    title: key.category,
                    rootDisplayName: value.rootDisplayName,
                    rootID: key.rootID,
                    rootPath: root?.path,
                    allocatedBytes: value.allocatedBytes,
                    logicalBytes: value.logicalBytes,
                    entryCount: value.entryCount,
                    newestModificationDate: value.newestModificationDate,
                    risk: key.risk,
                    isProtected: key.isProtected
                )
            }
            let allocated = components.reduce(UInt64(0)) { $0.addingClamped($1.allocatedBytes) }
            let logical = components.reduce(UInt64(0)) { $0.addingClamped($1.logicalBytes) }
            let reclaimable = components
                .filter { !$0.isProtected && $0.risk == .rebuildableCache }
                .reduce(UInt64(0)) { $0.addingClamped($1.allocatedBytes) }
            let skipped = skippedBySource[candidate.id, default: 0]
            let inventory = providerInventories[candidate.id]
            let resourceTree = Self.completeResourceTree(
                sourceID: candidate.id,
                physicalNodes: Self.makeResourceTree(
                    audits: audits,
                    candidate: candidate,
                    components: components,
                    simulatorObjects: simulatorObjects,
                    blockedCleanupRootIDs: skipped > 0
                        ? Set(candidate.roots.map(\.id)) : blockedCleanupRootIDs
                ),
                inventoryNodes: inventory?.nodes ?? []
            )
            return StorageSourceResult(
                descriptor: candidate.descriptor,
                availability: skipped == 0 ? candidate.availability : .permissionLimited,
                allocatedBytes: allocated,
                logicalBytes: logical,
                entryCount: components.reduce(0) { $0 + $1.entryCount },
                reclaimableCandidateBytes: reclaimable,
                components: components,
                resourceTree: resourceTree,
                inventoryDiagnostic: inventory?.diagnostic,
                skippedEntryCount: skipped,
                diagnostic: skipped == 0 ? candidate.diagnostic : "Some locations could not be read"
            )
        }
        let total = results.reduce(UInt64(0)) { $0.addingClamped($1.allocatedBytes) }
            .addingClamped(conflictBytes)
        let displayVolumes = Dictionary(
            grouping: mountedVolumes.filter { $0.totalCapacity > 0 },
            by: \.id
        )
        .values
        .compactMap { matches in
            matches.min { lhs, rhs in
                if lhs.mountPath == "/" { return true }
                if rhs.mountPath == "/" { return false }
                return lhs.mountPath.count < rhs.mountPath.count
            }
        }
        let volumes = displayVolumes
            .map { volume in
                StorageVolumeSnapshot(
                    id: volume.id,
                    name: volume.name,
                    mountPath: volume.mountPath,
                    totalCapacity: UInt64(max(0, volume.totalCapacity)),
                    availableCapacity: UInt64(max(0, volume.availableCapacity)),
                    sourceUsages: (volumeUsage[volume.id] ?? [:])
                        .map { StorageVolumeSourceUsage(sourceID: $0.key, allocatedBytes: $0.value) }
                        .sorted { lhs, rhs in
                            if lhs.allocatedBytes != rhs.allocatedBytes {
                                return lhs.allocatedBytes > rhs.allocatedBytes
                            }
                            return lhs.sourceID.rawValue < rhs.sourceID.rawValue
                        },
                    conflictBytes: conflictsByVolume[volume.id],
                    capacityUnknown: volume.availableCapacity < 0 ? true : nil
                )
            }
            .sorted { lhs, rhs in
                if lhs.mountPath == "/" { return true }
                if rhs.mountPath == "/" { return false }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        return StorageAnalysisSnapshot(
            scannedAt: Date(),
            results: results,
            totalAllocatedBytes: total,
            conflictBytes: conflictBytes,
            measuredEntryCount: ledger.processedEntryCount,
            skippedEntryCount: skippedBySource.values.reduce(0, +),
            volumes: volumes,
            includesRetainedSources: session != nil,
            accountingSessionID: sessionID,
            accountingRevision: sessionRevision
        )
    }

    private nonisolated static func completeResourceTree(
        sourceID: StorageSourceID,
        physicalNodes: [StorageResourceNode],
        inventoryNodes: [StorageResourceNode]
    ) -> [StorageResourceNode] {
        guard sourceID == .docker || sourceID == .podman else { return physicalNodes }
        let inventoryNodes = sourceID == .podman
            ? namespaceContainerInventory(inventoryNodes, sourceID: sourceID)
            : inventoryNodes
        let isPodman = sourceID == .podman
        let sourceTitle = isPodman ? "Podman" : "Docker"
        let physicalBytes = physicalNodes.reduce(UInt64.zero) {
            $0.addingClamped($1.allocatedBytes)
        }
        var nodes = [StorageResourceNode(
            id: "\(sourceID.rawValue).physical-storage",
            kind: .dockerStorage,
            title: sourceTitle,
            detail: isPodman
                ? "Podman machine、容器层与宿主机状态"
                : "Docker Desktop 虚拟磁盘、维护副本、日志与状态",
            titleLocalization: StorageLocalizedText(
                "%@ 宿主机物理存储",
                arguments: [sourceTitle]
            ),
            symbol: "internaldrive.fill",
            allocatedBytes: physicalBytes,
            logicalBytes: physicalNodes.reduce(UInt64.zero) {
                $0.addingClamped($1.logicalBytes)
            },
            entryCount: physicalNodes.reduce(0) { $0 + $1.entryCount },
            risk: .environmentOrRuntime,
            evidence: .fileSystemAllocated,
            isProtected: true,
            children: physicalNodes
        )]
        if !inventoryNodes.isEmpty {
            nodes.append(StorageResourceNode(
                id: "\(sourceID.rawValue).engine-objects",
                kind: .dockerStorage,
                title: sourceTitle,
                detail: "提供者报告的镜像、容器、Volume 与构建缓存；对象可能共享底层数据",
                titleLocalization: StorageLocalizedText(
                    "%@ Engine 资源",
                    arguments: [sourceTitle]
                ),
                symbol: "point.3.connected.trianglepath.dotted",
                allocatedBytes: 0,
                logicalBytes: 0,
                entryCount: inventoryNodes.reduce(0) { $0 + $1.entryCount },
                risk: .environmentOrRuntime,
                evidence: .providerReported,
                isProtected: true,
                children: inventoryNodes
            ))
        }
        return nodes
    }

    private nonisolated static func namespaceContainerInventory(
        _ nodes: [StorageResourceNode],
        sourceID: StorageSourceID
    ) -> [StorageResourceNode] {
        nodes.map { node in
            let target: StorageResourceCleanupTarget?
            switch node.cleanupTarget {
            case .dockerImage(let id) where sourceID == .podman:
                target = .podmanImage(id: id)
            case .dockerContainer(let id) where sourceID == .podman:
                target = .podmanContainer(id: id)
            case .dockerVolume(let name) where sourceID == .podman:
                target = .podmanVolume(name: name)
            default:
                target = node.cleanupTarget
            }
            return StorageResourceNode(
                id: sourceID == .podman ? node.id.replacingOccurrences(of: "docker.", with: "podman.") : node.id,
                kind: node.kind,
                title: node.title,
                detail: node.detail,
                titleLocalization: node.titleLocalization,
                detailLocalization: node.detailLocalization,
                symbol: node.symbol,
                allocatedBytes: node.allocatedBytes,
                logicalBytes: node.logicalBytes,
                entryCount: node.entryCount,
                risk: node.risk,
                evidence: node.evidence,
                isProtected: node.isProtected,
                cleanupTarget: target,
                children: namespaceContainerInventory(node.children, sourceID: sourceID)
            )
        }
    }

    private nonisolated static func makeResourceTree(
        audits: [String: StorageCacheAudit],
        candidate: StorageSourceCandidate,
        components: [StorageComponent],
        simulatorObjects: [SimulatorObjectKey: StorageObjectAccumulator],
        blockedCleanupRootIDs: Set<String>
    ) -> [StorageResourceNode] {
        if candidate.id == .simulators {
            return makeSimulatorResourceTree(
                candidate: candidate,
                components: components,
                objects: simulatorObjects
            )
        }
        let componentsByRoot = Dictionary(grouping: components, by: \.rootID)
        let nodes = candidate.roots.compactMap {
            makeRootResourceNode(
                root: $0, components: componentsByRoot[$0.id] ?? [],
                audit: audits[$0.id],
                allowsCleanup: !blockedCleanupRootIDs.contains($0.id)
            )
        }
        if candidate.id == .go,
           let module = nodes.first(where: { $0.id == "go.module-cache" }),
           let download = nodes.first(where: { $0.id == "go.module-download-cache" }) {
            // go clean -modcache includes the nested download cache. Represent
            // that scope in both the tree and the selected operation's size.
            let combined = StorageResourceNode(
                id: module.id, kind: module.kind, title: module.title,
                detail: module.detail, symbol: module.symbol,
                allocatedBytes: module.allocatedBytes.addingClamped(download.allocatedBytes),
                logicalBytes: module.logicalBytes.addingClamped(download.logicalBytes),
                entryCount: module.entryCount + download.entryCount,
                risk: module.risk, evidence: module.evidence, isProtected: module.isProtected,
                cleanupTarget: module.cleanupTarget, children: module.children + [download]
            )
            return nodes.filter { $0.id != module.id && $0.id != download.id } + [combined]
        }
        guard candidate.id == .workspace else { return nodes }
        return groupRepositoryNodes(nodes, roots: candidate.roots)
    }

    private nonisolated static func makeSimulatorResourceTree(
        candidate: StorageSourceCandidate,
        components: [StorageComponent],
        objects: [SimulatorObjectKey: StorageObjectAccumulator]
    ) -> [StorageResourceNode] {
        let rootsByID = Dictionary(uniqueKeysWithValues: candidate.roots.map { ($0.id, $0) })
        let deviceRootIDs = Set(candidate.roots.filter { $0.id.hasSuffix(".devices") }.map(\.id))
        let runtimeRootIDs = Set(candidate.roots.filter { $0.id.contains("runtime") }.map(\.id))

        let deviceNodes = objects.compactMap { key, value -> StorageResourceNode? in
            guard deviceRootIDs.contains(key.rootID),
                  let root = rootsByID[key.rootID],
                  let objectURL = simulatorObjectURL(root: root, identifier: key.identifier),
                  let metadata = SimulatorStorageMetadata.device(
                    at: objectURL,
                    identifier: key.identifier
                  ) else { return nil }
            return StorageResourceNode(
                id: "\(key.rootID).object.\(key.identifier)",
                kind: .location,
                title: metadata.title,
                detail: metadata.detail,
                symbol: "iphone.gen3",
                allocatedBytes: value.allocatedBytes,
                logicalBytes: value.logicalBytes,
                entryCount: value.entryCount,
                risk: value.risk,
                evidence: .fileSystemAllocated,
                isProtected: value.isProtected,
                cleanupTarget: .simulatorDevice(identifier: key.identifier)
            )
        }
        .sorted(by: resourceNodeSort)

        let runtimeNodes = objects.compactMap { key, value -> StorageResourceNode? in
            guard runtimeRootIDs.contains(key.rootID),
                  let root = rootsByID[key.rootID],
                  let objectURL = simulatorObjectURL(root: root, identifier: key.identifier),
                  let metadata = SimulatorStorageMetadata.runtime(
                    at: objectURL,
                    identifier: key.identifier
                  ) else { return nil }
            let cleanupTarget: StorageResourceCleanupTarget?
            if objectURL.pathExtension == "asset" {
                cleanupTarget = pathIdentity(objectURL.path).map {
                    .simulatorRuntimeAsset(path: objectURL.path, identity: $0)
                }
            } else {
                cleanupTarget = pathIdentity(objectURL.path).map {
                    .simulatorRuntime(
                        identifier: SimulatorStorageMetadata.runtimeIdentifier(
                            at: objectURL,
                            fallback: key.identifier
                        ),
                        path: objectURL.path,
                        identity: $0
                    )
                }
            }
            return StorageResourceNode(
                id: "\(key.rootID).object.\(key.identifier)",
                kind: .location,
                title: metadata.title,
                detail: simulatorRuntimeSourceDetail(rootID: key.rootID),
                symbol: "shippingbox.fill",
                allocatedBytes: value.allocatedBytes,
                logicalBytes: value.logicalBytes,
                entryCount: value.entryCount,
                risk: value.risk,
                evidence: .fileSystemAllocated,
                isProtected: value.isProtected,
                cleanupTarget: cleanupTarget
            )
        }
        .sorted(by: resourceNodeSort)

        var nodes: [StorageResourceNode] = []
        if let node = simulatorGroupNode(
            id: "simulators.devices",
            title: "模拟器设备",
            detail: "按具体设备名称与 Runtime 展示",
            symbol: "iphone.gen3",
            rootIDs: deviceRootIDs,
            components: components,
            children: deviceNodes
        ) {
            nodes.append(node)
        }
        if let node = simulatorGroupNode(
            id: "simulators.runtimes",
            title: "模拟器运行时",
            detail: "按已安装 Runtime 名称展示",
            symbol: "shippingbox.fill",
            rootIDs: runtimeRootIDs,
            components: components,
            children: runtimeNodes
        ) {
            nodes.append(node)
        }

        let aggregateRootIDs = deviceRootIDs.union(runtimeRootIDs)
        nodes.append(contentsOf: candidate.roots.compactMap { root in
            guard !aggregateRootIDs.contains(root.id) else { return nil }
            return makeRootResourceNode(root: root, components: components)
        })
        return nodes
    }

    private nonisolated static func simulatorObjectURL(
        root: StorageSourceRoot,
        identifier: String
    ) -> URL? {
        let url = URL(fileURLWithPath: root.path, isDirectory: true)
            .appending(path: identifier, directoryHint: .isDirectory)
        var value = stat()
        guard lstat(url.path, &value) == 0,
              (value.st_mode & S_IFMT) != S_IFLNK else { return nil }
        return url
    }

    private nonisolated static func simulatorGroupNode(
        id: String,
        title: String,
        detail: String,
        symbol: String,
        rootIDs: Set<String>,
        components: [StorageComponent],
        children: [StorageResourceNode]
    ) -> StorageResourceNode? {
        let matching = components.filter { component in
            component.rootID.map(rootIDs.contains) == true
        }
        guard !matching.isEmpty else { return nil }
        return StorageResourceNode(
            id: id,
            kind: .location,
            title: title,
            detail: detail,
            symbol: symbol,
            allocatedBytes: matching.reduce(UInt64.zero) { $0.addingClamped($1.allocatedBytes) },
            logicalBytes: matching.reduce(UInt64.zero) { $0.addingClamped($1.logicalBytes) },
            entryCount: matching.reduce(0) { $0 + $1.entryCount },
            risk: matching.map(\.risk).max() ?? .environmentOrRuntime,
            evidence: .fileSystemAllocated,
            isProtected: matching.contains(where: \.isProtected),
            children: children
        )
    }

    private nonisolated static func makeRootResourceNode(
        root: StorageSourceRoot,
        components: [StorageComponent],
        audit: StorageCacheAudit? = nil,
        allowsCleanup: Bool = true
    ) -> StorageResourceNode? {
        let rootComponents = components.filter { $0.rootID == root.id }
        guard !rootComponents.isEmpty else { return nil }
        let cleanupTarget = allowsCleanup ? cleanupTarget(for: root, components: rootComponents, audit: audit) : nil
        let children = rootComponents.map { component in
            StorageResourceNode(
                id: component.id,
                kind: .category,
                title: component.title,
                symbol: resourceSymbol(for: component.risk),
                allocatedBytes: component.allocatedBytes,
                logicalBytes: component.logicalBytes,
                entryCount: component.entryCount,
                risk: component.risk,
                evidence: component.evidence,
                isProtected: component.isProtected
            )
        }
        return StorageResourceNode(
            id: root.id,
            kind: resourceKind(for: root),
            title: root.displayName,
            detail: resourceDetail(for: root),
            symbol: resourceSymbol(for: root),
            allocatedBytes: rootComponents.reduce(UInt64.zero) {
                $0.addingClamped($1.allocatedBytes)
            },
            logicalBytes: rootComponents.reduce(UInt64.zero) {
                $0.addingClamped($1.logicalBytes)
            },
            entryCount: rootComponents.reduce(0) { $0 + $1.entryCount },
            risk: rootComponents.map(\.risk).max() ?? root.defaultRisk,
            evidence: .fileSystemAllocated,
            isProtected: rootComponents.contains(where: \.isProtected),
            cleanupTarget: cleanupTarget,
            children: children
        )
    }

    private nonisolated static func resourceNodeSort(
        _ lhs: StorageResourceNode,
        _ rhs: StorageResourceNode
    ) -> Bool {
        if lhs.allocatedBytes != rhs.allocatedBytes {
            return lhs.allocatedBytes > rhs.allocatedBytes
        }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    private nonisolated static func simulatorRuntimeSourceDetail(rootID: String) -> String {
        if rootID.contains("downloaded-runtime") { return "系统下载资源" }
        if rootID.contains("legacy-system-runtime") { return "系统安装" }
        return "用户安装"
    }

    private nonisolated static func cleanupTarget(
        for root: StorageSourceRoot,
        components: [StorageComponent], audit: StorageCacheAudit?
    ) -> StorageResourceCleanupTarget? {
        var linkValue = stat()
        guard lstat(root.path, &linkValue) == 0,
              (linkValue.st_mode & S_IFMT) != S_IFLNK else { return nil }
        guard let identity = pathIdentity(root.path) else { return nil }
        if let context = root.resourceContext {
            guard context.isCleanupAllowed, context.identity == identity else { return nil }
            switch context.kind {
            case .repository:
                return .trashRepository(path: root.path, identity: identity)
            case .worktree:
                guard let parentPath = context.parentPath else { return nil }
                return .removeGitWorktree(
                    path: root.path,
                    mainRepositoryPath: parentPath,
                    identity: identity
                )
            }
        }
        if root.id == "go.module-cache", root.sourceID == .go {
            // Official group-level operation: `go clean -modcache` clears the
            // whole module cache (including the download cache). Module
            // sources are expensive to rebuild, so this stays opt-in and is
            // never part of the default safe selection.
            return .goModuleCache(path: root.path, identity: identity)
        }
        guard let audit, audit.safe, root.kind == .directory,
              components.allSatisfy({ !$0.isProtected && $0.risk == .rebuildableCache }) else {
            return nil
        }
        return .removePathContents(
            path: root.path,
            identity: identity,
            sourceID: root.sourceID,
            rootID: root.id, audit: audit
        )
    }

    private nonisolated static func pathIdentity(_ path: String) -> StoragePathIdentity? {
        let resolvedPath = URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        var value = stat()
        guard stat(resolvedPath, &value) == 0 else { return nil }
        return StoragePathIdentity(device: UInt64(value.st_dev), inode: UInt64(value.st_ino))
    }

    private nonisolated static func resourceKind(for root: StorageSourceRoot) -> StorageResourceKind {
        switch root.resourceContext?.kind {
        case .repository: .repository
        case .worktree: .worktree
        case nil: root.sourceID == .docker ? .dockerStorage : .location
        }
    }

    private nonisolated static func resourceDetail(for root: StorageSourceRoot) -> String {
        guard let context = root.resourceContext else { return root.path }
        let relationship = context.kind == .worktree ? "worktree" : "主仓库"
        if let branch = context.branch, !branch.isEmpty {
            return "\(relationship) · \(branch) · \(root.path)"
        }
        return "\(relationship) · \(root.path)"
    }

    private nonisolated static func resourceSymbol(for root: StorageSourceRoot) -> String {
        switch root.resourceContext?.kind {
        case .repository: return "folder.badge.gearshape"
        case .worktree: return "arrow.triangle.branch"
        case nil:
            if root.kind == .file { return "doc.zipper" }
            return "folder"
        }
    }

    private nonisolated static func resourceSymbol(for risk: StorageRiskLevel) -> String {
        switch risk {
        case .rebuildableCache: "arrow.triangle.2.circlepath"
        case .sharedOrExpensive: "shippingbox"
        case .environmentOrRuntime: "gearshape.2"
        case .protectedUserData: "lock.shield"
        }
    }

    private nonisolated static func groupRepositoryNodes(
        _ nodes: [StorageResourceNode],
        roots: [StorageSourceRoot]
    ) -> [StorageResourceNode] {
        let rootsByID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        let grouped = Dictionary(grouping: nodes) { node in
            rootsByID[node.id]?.resourceContext?.groupID ?? node.id
        }
        let repositories = grouped.values.compactMap { group -> StorageResourceNode? in
            guard let main = group.first(where: { $0.kind == .repository }) else {
                return group.first
            }
            let worktrees = group
                .filter { $0.kind == .worktree }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            guard !worktrees.isEmpty else { return main }
            return StorageResourceNode(
                id: main.id,
                kind: main.kind,
                title: main.title,
                detail: main.detail,
                symbol: main.symbol,
                allocatedBytes: main.allocatedBytes.addingClamped(
                    worktrees.reduce(UInt64.zero) { $0.addingClamped($1.allocatedBytes) }
                ),
                logicalBytes: main.logicalBytes.addingClamped(
                    worktrees.reduce(UInt64.zero) { $0.addingClamped($1.logicalBytes) }
                ),
                entryCount: main.entryCount + worktrees.reduce(0) { $0 + $1.entryCount },
                risk: main.risk,
                evidence: .fileSystemAllocated,
                isProtected: main.isProtected,
                cleanupTarget: main.cleanupTarget,
                children: main.children + worktrees
            )
        }

        var parentGroups: [String: [StorageResourceNode]] = [:]
        var standalone: [StorageResourceNode] = []
        for node in repositories {
            guard node.kind == .repository,
                  let root = rootsByID[node.id],
                  root.resourceContext?.kind == .repository else {
                standalone.append(node)
                continue
            }
            let parentPath = URL(fileURLWithPath: root.path)
                .deletingLastPathComponent()
                .standardizedFileURL
                .path
            parentGroups[parentPath, default: []].append(node)
        }

        var result = standalone
        for (parentPath, children) in parentGroups {
            guard children.count > 1 else {
                result.append(contentsOf: children)
                continue
            }
            let sortedChildren = children.sorted(by: resourceNodeSort)
            result.append(StorageResourceNode(
                id: "workspace.parent.\(stablePathHash(parentPath))",
                kind: .location,
                title: URL(fileURLWithPath: parentPath).lastPathComponent,
                detailLocalization: [StorageLocalizedText(
                    "上级目录 · %@",
                    arguments: [parentPath]
                )],
                symbol: "folder.fill",
                allocatedBytes: sortedChildren.reduce(UInt64.zero) {
                    $0.addingClamped($1.allocatedBytes)
                },
                logicalBytes: sortedChildren.reduce(UInt64.zero) {
                    $0.addingClamped($1.logicalBytes)
                },
                entryCount: sortedChildren.reduce(0) { $0 + $1.entryCount },
                risk: .environmentOrRuntime,
                evidence: .fileSystemAllocated,
                isProtected: false,
                children: sortedChildren
            ))
        }
        return result.sorted { lhs, rhs in
            if lhs.allocatedBytes != rhs.allocatedBytes { return lhs.allocatedBytes > rhs.allocatedBytes }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    private nonisolated static func stablePathHash(_ path: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    public nonisolated static func currentVolumeSnapshots() -> [StorageVolumeSnapshot] {
        collectMountedVolumes().map { volume in
            StorageVolumeSnapshot(id: volume.id, name: volume.name, mountPath: volume.mountPath,
                                  totalCapacity: UInt64(max(0, volume.totalCapacity)),
                                  availableCapacity: UInt64(max(0, volume.availableCapacity)), sourceUsages: [],
                                  capacityUnknown: volume.availableCapacity < 0)
        }.sorted { $0.mountPath < $1.mountPath }
    }

    nonisolated private static func collectMountedVolumes() -> [VolumeInfo] {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeIsRemovableKey, .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeUUIDStringKey, .volumeIdentifierKey
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys),
            options: [.skipHiddenVolumes]
        ) ?? []
        return urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: keys)
            guard values?.volumeIsLocal == true, values?.volumeIsReadOnly == false else { return nil }
            let total = Int64(values?.volumeTotalCapacity ?? 0)
            guard total > 0 else { return nil }
            let identifier = values?.volumeUUIDString
                ?? values?.volumeIdentifier.map { String(describing: $0) }
                ?? "mount:\(url.standardizedFileURL.path)"
            let fallbackName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            return VolumeInfo(
                id: identifier,
                name: values?.volumeName ?? fallbackName,
                mountPath: url.standardizedFileURL.path,
                totalCapacity: total,
                availableCapacity: Int64(values?.volumeAvailableCapacity ?? -1),
                isLocal: true,
                isWritable: true,
                hasStableIdentity: values?.volumeUUIDString != nil || values?.volumeIdentifier != nil,
                isRemovable: values?.volumeIsRemovable ?? true,
                physicalDiskBSDNames: []
            )
        }
    }

    private func merge(
        outputs: [StorageSourceScanOutput],
        orderedBy candidates: [StorageSourceCandidate]
    ) throws -> StorageMergedScanOutput {
        let bySource = Dictionary(uniqueKeysWithValues: outputs.map { ($0.sourceID, $0) })
        let ordered = candidates.compactMap { bySource[$0.id] }
        let skipped = Dictionary(uniqueKeysWithValues: ordered.map { ($0.sourceID, $0.skippedRootCount) })
        if ordered.count == 1, let output = ordered.first {
            return StorageMergedScanOutput(parts: ordered, duplicates: [:], skippedBySource: skipped,
                processedEntryCount: output.ledger.count, processedBytes: output.processedBytes)
        }
        // Keep the original dictionaries. Only colliding identities need combined claims.
        var owners: [StoragePhysicalIdentity: Int] = [:]
        var duplicates: [StoragePhysicalIdentity: StorageLedgerEntry] = [:]
        var bytes: UInt64 = 0
        owners.reserveCapacity(ordered.reduce(0) { $0 + $1.ledger.count })
        for (index, output) in ordered.enumerated() {
            for (offset, pair) in output.ledger.enumerated() {
                if offset.isMultiple(of: 1024) { try Task.checkCancellation() }
                let (identity, entry) = pair
                let first = owners.updateValue(index, forKey: identity)
                if first == nil {
                    bytes = bytes.addingClamped(entry.allocatedBytes)
                } else if let first, var merged = duplicates[identity] ?? ordered[first].ledger[identity] {
                    merged.include(entry.first.value)
                    for claim in entry.extra { merged.include(claim) }
                    duplicates[identity] = merged
                }
            }
        }
        return StorageMergedScanOutput(parts: ordered, duplicates: duplicates, skippedBySource: skipped,
            processedEntryCount: owners.count, processedBytes: bytes)
    }
}

// Owned exclusively by StorageAnalysisSession. A dropped or truncated event
// invalidates the entire stream instead of making a negative lookup authoritative.
private final class StorageChangeStream {
    let pointer: OpaquePointer
    init?(paths: [String]) {
        let names = paths.map { $0 as NSString }
        let handle = withExtendedLifetime(names) {
            names.map(\.utf8String).withUnsafeBufferPointer {
                dm_fsevent_watcher_create_paths($0.baseAddress, Int32($0.count))
            }
        }
        guard let handle else { return nil }
        guard dm_fsevent_watcher_start(handle) != 0 else { dm_fsevent_watcher_destroy(handle); return nil }
        pointer = handle
    }
    deinit { dm_fsevent_watcher_destroy(pointer) }

    func changes() -> [String]? {
        dm_fsevent_watcher_flush(pointer)
        var events = Array(repeating: DMFileChangeEvent(), count: 512)
        var gap: Int32 = 0
        let count = dm_fsevent_watcher_drain(pointer, &events, 512, &gap)
        guard gap == 0, count >= 0, count < 512 else { return nil }
        return events.prefix(Int(count)).map { event in
            withUnsafeBytes(of: event.path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }
}

/// Retains physical identities across local refreshes, so a hard link or an
/// overlapping workspace cannot be counted again when only one source changes.
public actor StorageAnalysisSession {
    fileprivate struct State: Sendable {
        let sessionID: UUID
        let revision: UInt64
        let candidates: [StorageSourceCandidate]
        let outputs: [StorageSourceScanOutput]
        let inventories: [StorageSourceID: DockerStorageInventory]
    }

    private let id = UUID()
    private var revision: UInt64 = 0
    private var candidatesByID: [StorageSourceID: StorageSourceCandidate] = [:]
    private var outputsByID: [StorageSourceID: StorageSourceScanOutput] = [:]
    private var inventoriesByID: [StorageSourceID: DockerStorageInventory] = [:]

    private let incremental: Bool
    private var watch: StorageChangeStream?
    private var rootKeys = [String: StoragePathIdentity]()
    private var eligible: Set<StorageSourceID> = []
    private var pendingBaseline = false
    public private(set) var reusedSourceIDs: Set<StorageSourceID> = []

    public init(incremental: Bool = false) { self.incremental = incremental }

    /// Reuse physical identities to exclude the part of the tree that was
    /// already charged to a specialized provider, including out-of-tree links.
    public func directoryBoundary(revision expected: UInt64?) -> StorageDirectoryBoundary? {
        guard expected == revision else { return nil }
        let tables = outputsByID.values.map(\.ledger)
        return StorageDirectoryBoundary(paths: candidatesByID.values.flatMap { $0.roots.map(\.path) }) { device, inode in
            let key = StoragePhysicalIdentity(device: device, inode: inode)
            return tables.contains { $0[key] != nil }
        }
    }

    fileprivate func prepareReuse(_ candidates: [StorageSourceCandidate], force: Bool) -> [StorageSourceID: StorageSourceScanOutput] {
        guard incremental else { return [:] }
        reusedSourceIDs.removeAll()
        let roots = candidates.flatMap(\.roots)
        guard !roots.isEmpty, roots.count <= 512 else { watch = nil; return [:] }
        var paths = [StorageSourceID: [String]]()
        var keys = [String: StoragePathIdentity]()
        for root in roots {
            let path = URL(fileURLWithPath: root.path).resolvingSymlinksInPath().standardizedFileURL.path
            var info = stat()
            guard stat(path, &info) == 0 else { watch = nil; return [:] }
            keys[path] = StoragePathIdentity(device: UInt64(info.st_dev), inode: info.st_ino)
            paths[root.sourceID, default: []].append(path)
        }
        // A cancelled or overlapping refresh cannot certify a fresh baseline.
        defer { pendingBaseline = true }
        guard !force, !pendingBaseline, rootKeys == keys, let stream = watch,
              let changes = stream.changes() else {
            watch = StorageChangeStream(paths: Array(keys.keys))
            rootKeys = keys
            eligible.removeAll()
            return [:]
        }
        for candidate in candidates where candidate == candidatesByID[candidate.id] {
            let id = candidate.id
            guard eligible.contains(id), outputsByID[id]?.skippedRootCount == 0,
                  !(paths[id] ?? []).contains(where: { root in changes.contains { path in
                      VolumePathResolver.contains(path: path, in: root) || VolumePathResolver.contains(path: root, in: path)
                  } }) else { continue }
            reusedSourceIDs.insert(id)
        }
        return outputsByID.filter { reusedSourceIDs.contains($0.key) }
    }

    fileprivate func recordReuse(_ ids: Set<StorageSourceID>) { reusedSourceIDs = ids }
    public func resetWatch() { watch = nil }
    public func resetScope() {
        watch = nil
        outputsByID.removeAll()
        candidatesByID.removeAll()
        inventoriesByID.removeAll()
        eligible.removeAll()
        pendingBaseline = false
    }
    public var isEmpty: Bool { outputsByID.isEmpty }

    fileprivate func candidatesForRefresh(_ detected: [StorageSourceCandidate]) -> [StorageSourceCandidate] {
        detected.map { candidate in
            if candidate.id == .workspace, candidate.roots.isEmpty,
               let retained = candidatesByID[.workspace] { return retained }
            return candidate
        }
    }

    fileprivate func relatedSourceIDs(
        to sourceID: StorageSourceID,
        detected: [StorageSourceCandidate]
    ) -> Set<StorageSourceID> {
        let allCandidates = candidatesByID.merging(
            Dictionary(uniqueKeysWithValues: detected.map { ($0.id, $0) }),
            uniquingKeysWith: { _, new in new }
        )
        let pathsBySource = allCandidates.mapValues { candidate in
            candidate.roots.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path }
        }
        var related: Set<StorageSourceID> = [sourceID]
        var pending = [sourceID]
        while let current = pending.popLast() {
            let identities = outputsByID[current]?.ledger
            let paths = pathsBySource[current] ?? candidatesByID[current]?.roots.map(\.path) ?? []
            for candidateID in Set(allCandidates.keys).subtracting(related) {
                let overlaps = (pathsBySource[candidateID] ?? []).contains { path in
                    paths.contains { other in
                        VolumePathResolver.contains(path: path, in: other)
                            || VolumePathResolver.contains(path: other, in: path)
                    }
                }
                let sharesIdentities = outputsByID[candidateID]?.ledger.keys.contains {
                    identities?[$0] != nil
                } == true
                if overlaps || sharesIdentities {
                    related.insert(candidateID)
                    pending.append(candidateID)
                }
            }
        }
        return related
    }

    fileprivate func commit(
        candidates: [StorageSourceCandidate],
        outputs: [StorageSourceScanOutput],
        inventories: [StorageSourceID: DockerStorageInventory],
        refreshedSourceIDs: Set<StorageSourceID>?
    ) throws -> State {
        try Task.checkCancellation()
        if let refreshedSourceIDs {
            eligible.subtract(refreshedSourceIDs)
            for sourceID in refreshedSourceIDs {
                candidatesByID.removeValue(forKey: sourceID)
                outputsByID.removeValue(forKey: sourceID)
                inventoriesByID.removeValue(forKey: sourceID)
            }
        } else {
            if pendingBaseline {
                eligible = Set(candidates.map(\.id))
                pendingBaseline = false
            } else { watch = nil }
            // Repository discovery is on demand; retain its measured identities
            // as well as its display result when a general refresh defers it.
            let keepsWorkspace = !candidates.contains { $0.id == .workspace }
            candidatesByID = keepsWorkspace ? candidatesByID.filter { $0.key == .workspace } : [:]
            outputsByID = keepsWorkspace ? outputsByID.filter { $0.key == .workspace } : [:]
            inventoriesByID = [:]
        }
        for candidate in candidates { candidatesByID[candidate.id] = candidate }
        for output in outputs { outputsByID[output.sourceID] = output }
        for (id, inventory) in inventories { inventoriesByID[id] = inventory }
        revision &+= 1
        return State(
            sessionID: id,
            revision: revision,
            candidates: candidatesByID.values.sorted { $0.id.rawValue < $1.id.rawValue },
            outputs: Array(outputsByID.values),
            inventories: inventoriesByID
        )
    }
}

// No file paths are retained for ordinary entries. Child counts and a
// commutative inode/ctime stamp are checked in bulk before ledger reuse.
fileprivate struct StorageValidationIndex: Sendable {
    private var directories = [String]()
    private var root: String?
    private var stamp: UInt64 = 0
    private var count: UInt64 = 0
    private var eligible = true

    mutating func record(_ info: stat, path: String, descend: Bool = true) {
        guard eligible else { return }
        if count == 0 { root = path }
        if descend && info.st_mode & S_IFMT == S_IFDIR {
            guard directories.count < 32_768 else { eligible = false; directories = []; return }
            directories.append(path)
        }
        count += 1
        stamp &+= Self.digest(info)
    }

    private static func digest(_ value: stat) -> UInt64 {
        dm_storage_stamp(value.st_ino, Int64(value.st_ctimespec.tv_sec), Int64(value.st_ctimespec.tv_nsec))
    }

    func matches() async -> Bool {
        var info = stat()
        guard eligible, let root, lstat(root, &info) == 0 else { return false }
        var observed = Self.digest(info)
        var items: UInt64 = 1
        // A small bounded group keeps APFS metadata I/O in flight. No file
        // contents are read and all failures fall back to a real scan.
        let workers = directories.count >= 256 ? 6 : (directories.count >= 32 ? 3 : 1)
        let parts = await withTaskGroup(of: (UInt64, UInt64)?.self) { group in
            for offset in 0..<workers {
                group.addTask {
                    var partial: UInt64 = 0
                    var entries: UInt64 = 0
                    for i in stride(from: offset, to: directories.count, by: workers) {
                        guard !Task.isCancelled,
                              dm_storage_directory_stamp(directories[i], &partial, &entries) == 1 else { return nil }
                    }
                    return (partial, entries)
                }
            }
            var results = [(UInt64, UInt64)]()
            for await part in group {
                if let part { results.append(part) } else { group.cancelAll() }
            }
            return results
        }
        guard parts.count == workers else { return false }
        for (partial, entries) in parts {
            observed &+= partial
            items += entries
        }
        return items == count && stamp == observed
    }
}

fileprivate struct StorageSourceScanOutput: Sendable {
    let indexes: [StorageValidationIndex]
    let volumeBytes: [String: UInt64]
    let audits: [String: StorageCacheAudit]
    let sourceID: StorageSourceID
    let ledger: [StoragePhysicalIdentity: StorageLedgerEntry]
    let skippedRootCount: Int
    let processedEntryCount: Int
    let processedBytes: UInt64
}

private struct StorageRootScanOutput: Sendable {
    let rootOffset: Int
    let inventory: StorageValidationIndex
    let audit: StorageCacheAudit?
    let ledger: [StoragePhysicalIdentity: StorageLedgerEntry]
    let skippedRootCount: Int
    let processedEntryCount: Int
}

private struct StorageMergedScanOutput {
    let parts: [StorageSourceScanOutput]
    let duplicates: [StoragePhysicalIdentity: StorageLedgerEntry]

    func forEachEntry(_ apply: (StorageLedgerEntry) -> Void) throws {
        for part in parts {
            for (offset, pair) in part.ledger.enumerated() {
                if offset.isMultiple(of: 1024) { try Task.checkCancellation() }
                if duplicates.isEmpty || duplicates[pair.key] == nil { apply(pair.value) }
            }
        }
        for (offset, entry) in duplicates.values.enumerated() {
            if offset.isMultiple(of: 512) { try Task.checkCancellation() }
            apply(entry)
        }
    }

    let skippedBySource: [StorageSourceID: Int]
    let processedEntryCount: Int
    let processedBytes: UInt64
}

private final class StorageScanProgressAccumulator: @unchecked Sendable {
    private let minimumEmissionInterval: Duration = .seconds(1)
    private let lock = NSLock()
    private let clock = ContinuousClock()
    private let totalSourceCount: Int
    private let mountedVolumes: [VolumeInfo]
    private let progress: StorageAnalyzer.ProgressHandler?
    private struct WorkState {
        var entries: Int
        var bytes: UInt64
        var volumeBytes: [String: UInt64]
    }

    private struct SourceState {
        var entries: Int
        var bytes: UInt64
        var currentWork: String?
        var currentWorkIndex: Int?
        var totalWorkCount: Int?
        var completed: Bool
        var volumeBytes: [String: UInt64]
        var workStates: [String: WorkState]
    }

    private var sequence: UInt64 = 0

    func nextSequence() -> UInt64 {
        lock.withLock {
            sequence &+= 1
            return sequence
        }
    }

    private var latestBySource: [StorageSourceID: SourceState] = [:]
    private var completedSources = Set<StorageSourceID>()
    private var lastEmissionBySource: [StorageSourceID: ContinuousClock.Instant] = [:]

    init(
        totalSourceCount: Int,
        mountedVolumes: [VolumeInfo],
        progress: StorageAnalyzer.ProgressHandler?
    ) {
        self.totalSourceCount = totalSourceCount
        self.mountedVolumes = mountedVolumes
        self.progress = progress
    }

    func sourceStarted(_ sourceID: StorageSourceID, totalWorkCount: Int) {
        emit(
            sourceID: sourceID,
            workID: nil,
            entries: 0,
            bytes: 0,
            currentWork: nil,
            currentWorkIndex: nil,
            totalWorkCount: totalWorkCount,
            completed: false,
            volumeBytes: [:]
        )
    }

    func sourceProgress(
        _ sourceID: StorageSourceID,
        workID: String,
        processedEntryCount: Int,
        processedBytes: UInt64,
        sourceVolumeBytes: [String: UInt64],
        currentWork: String? = nil,
        currentWorkIndex: Int? = nil,
        totalWorkCount: Int? = nil
    ) {
        emit(
            sourceID: sourceID,
            workID: workID,
            entries: processedEntryCount,
            bytes: processedBytes,
            currentWork: currentWork,
            currentWorkIndex: currentWorkIndex,
            totalWorkCount: totalWorkCount,
            completed: false,
            volumeBytes: sourceVolumeBytes
        )
    }

    func sourceFinished(
        _ sourceID: StorageSourceID,
        processedEntryCount: Int,
        processedBytes: UInt64,
        sourceVolumeBytes: [String: UInt64]
    ) {
        emit(
            sourceID: sourceID,
            workID: nil,
            entries: processedEntryCount,
            bytes: processedBytes,
            currentWork: nil,
            currentWorkIndex: nil,
            totalWorkCount: nil,
            completed: true,
            volumeBytes: sourceVolumeBytes
        )
    }

    func currentVolumes() -> [StorageVolumeSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return makeVolumes()
    }

    private func emit(
        sourceID: StorageSourceID,
        workID: String?,
        entries: Int,
        bytes: UInt64,
        currentWork: String?,
        currentWorkIndex: Int?,
        totalWorkCount: Int?,
        completed: Bool,
        volumeBytes: [String: UInt64]
    ) {
        var update: StorageScanProgress?
        lock.lock()
        let previous = latestBySource[sourceID]
        if completed {
            latestBySource[sourceID] = SourceState(
                entries: entries,
                bytes: bytes,
                currentWork: previous?.currentWork,
                currentWorkIndex: previous?.currentWorkIndex,
                totalWorkCount: totalWorkCount ?? previous?.totalWorkCount,
                completed: true,
                volumeBytes: volumeBytes,
                workStates: previous?.workStates ?? [:]
            )
        } else if let workID {
            var workStates = previous?.workStates ?? [:]
            let previousWork = workStates[workID]
            let mergedWorkVolumes = volumeBytes.reduce(into: previousWork?.volumeBytes ?? [:]) {
                $0[$1.key] = max($0[$1.key, default: 0], $1.value)
            }
            workStates[workID] = WorkState(
                entries: max(previousWork?.entries ?? 0, entries),
                bytes: max(previousWork?.bytes ?? 0, bytes),
                volumeBytes: mergedWorkVolumes
            )
            let aggregate = workStates.values.reduce(
                into: (entries: 0, bytes: UInt64(0), volumes: [String: UInt64]())
            ) { result, work in
                result.entries += work.entries
                result.bytes = result.bytes.addingClamped(work.bytes)
                for (volumeID, volumeBytes) in work.volumeBytes {
                    result.volumes[volumeID, default: 0] =
                        result.volumes[volumeID, default: 0].addingClamped(volumeBytes)
                }
            }
            latestBySource[sourceID] = SourceState(
                entries: aggregate.entries,
                bytes: aggregate.bytes,
                currentWork: currentWork ?? previous?.currentWork,
                currentWorkIndex: currentWorkIndex ?? previous?.currentWorkIndex,
                totalWorkCount: totalWorkCount ?? previous?.totalWorkCount,
                completed: previous?.completed == true,
                volumeBytes: aggregate.volumes,
                workStates: workStates
            )
        } else {
            latestBySource[sourceID] = SourceState(
                entries: max(previous?.entries ?? 0, entries),
                bytes: max(previous?.bytes ?? 0, bytes),
                currentWork: currentWork ?? previous?.currentWork,
                currentWorkIndex: currentWorkIndex ?? previous?.currentWorkIndex,
                totalWorkCount: totalWorkCount ?? previous?.totalWorkCount,
                completed: previous?.completed == true,
                volumeBytes: volumeBytes,
                workStates: previous?.workStates ?? [:]
            )
        }
        if completed { completedSources.insert(sourceID) }
        let now = clock.now
        let intervalElapsed = lastEmissionBySource[sourceID].map {
            $0.duration(to: now) >= minimumEmissionInterval
        } ?? true
        if completed || intervalElapsed {
            lastEmissionBySource[sourceID] = now
            let totals = latestBySource.values.reduce(
                into: (entries: 0, bytes: UInt64(0))
            ) { result, value in
                result.entries += value.entries
                result.bytes = result.bytes.addingClamped(value.bytes)
            }
            sequence &+= 1
            update = StorageScanProgress(
                phase: .measuring,
                sequence: sequence,
                sourceID: sourceID,
                completedSourceCount: completedSources.count,
                totalSourceCount: totalSourceCount,
                processedEntryCount: totals.entries,
                processedBytes: totals.bytes,
                sourceProcessedEntryCount: latestBySource[sourceID]?.entries ?? entries,
                sourceProcessedBytes: latestBySource[sourceID]?.bytes ?? bytes,
                currentWork: latestBySource[sourceID]?.currentWork,
                currentWorkIndex: latestBySource[sourceID]?.currentWorkIndex,
                totalWorkCount: latestBySource[sourceID]?.totalWorkCount,
                sourceCompleted: latestBySource[sourceID]?.completed == true,
                volumes: makeVolumes()
            )
        }
        lock.unlock()
        if let update { progress?(update) }
    }

    private func makeVolumes() -> [StorageVolumeSnapshot] {
        let sourceUsagesByVolume = latestBySource.reduce(
            into: [String: [StorageVolumeSourceUsage]]()
        ) { result, source in
            for (volumeID, bytes) in source.value.volumeBytes where bytes > 0 {
                result[volumeID, default: []].append(StorageVolumeSourceUsage(
                    sourceID: source.key,
                    allocatedBytes: bytes
                ))
            }
        }
        return Dictionary(
            grouping: mountedVolumes.filter { $0.totalCapacity > 0 },
            by: \.id
        )
        .values
        .compactMap { matches in
            matches.min { lhs, rhs in
                if lhs.mountPath == "/" { return true }
                if rhs.mountPath == "/" { return false }
                return lhs.mountPath.count < rhs.mountPath.count
            }
        }
        .map { volume in
            StorageVolumeSnapshot(
                id: volume.id,
                name: volume.name,
                mountPath: volume.mountPath,
                totalCapacity: UInt64(max(0, volume.totalCapacity)),
                availableCapacity: UInt64(max(0, volume.availableCapacity)),
                sourceUsages: (sourceUsagesByVolume[volume.id] ?? []).sorted {
                    if $0.allocatedBytes != $1.allocatedBytes {
                        return $0.allocatedBytes > $1.allocatedBytes
                    }
                    return $0.sourceID.rawValue < $1.sourceID.rawValue
                },
                capacityUnknown: volume.availableCapacity < 0 ? true : nil
            )
        }
        .sorted { lhs, rhs in
            if lhs.mountPath == "/" { return true }
            if rhs.mountPath == "/" { return false }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

fileprivate struct StoragePhysicalIdentity: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
}

fileprivate struct StorageLedgerClaim: Hashable, Sendable {
    let sourceID: StorageSourceID
    let rootID: String
    let rootPath: String
    let simulatorObjectIdentifier: String?
    let modelAsset: StorageModelAsset?
    let category: String
    let risk: StorageRiskLevel
    let isProtected: Bool
}

// A root typically has millions of files but only a handful of classifications.
fileprivate final class StorageClaimBox: Sendable {
    let value: StorageLedgerClaim
    let volumeID: String?
    init(_ value: StorageLedgerClaim, volumeID: String?) { self.value = value; self.volumeID = volumeID }
}

fileprivate struct StorageLedgerEntry: Sendable {
    let first: StorageClaimBox
    let modifiedAt: Date
    let allocatedBytes: UInt64
    let logicalBytes: UInt64
    var volumeID: String? { first.volumeID }
    var extra: [StorageLedgerClaim] = []

    mutating func include(_ claim: StorageLedgerClaim) {
        if first.value != claim && !extra.contains(claim) { extra.append(claim) }
    }
}

private enum StorageClaimArbitrator {
    static func winner(for claims: [StorageLedgerClaim]) -> StorageLedgerClaim? {
        if claims.count <= 1 { return claims.first }
        let claims = claims.sorted { lhs, rhs in
            if lhs.isProtected != rhs.isProtected { return lhs.isProtected }
            if lhs.risk != rhs.risk { return lhs.risk > rhs.risk }
            let leftShared = lhs.modelAsset?.kind == .shared
            let rightShared = rhs.modelAsset?.kind == .shared
            if leftShared != rightShared { return leftShared }
            if lhs.rootPath.count != rhs.rootPath.count { return lhs.rootPath.count > rhs.rootPath.count }
            if lhs.rootID != rhs.rootID { return lhs.rootID < rhs.rootID }
            if lhs.modelAsset != rhs.modelAsset {
                // Prefer a verified repository over an unclassified hard-link alias.
                let a = lhs.modelAsset, b = rhs.modelAsset
                if a?.kind == .other || b?.kind == .other { return b?.kind == .other }
                return (a?.relativePath ?? "") < (b?.relativePath ?? "")
            }
            return lhs.category < rhs.category
        }
        if claims.contains(where: { $0.sourceID == .folders }), claims.contains(where: { $0.sourceID != .folders }) {
            return winner(for: claims.filter { $0.sourceID != .folders })
        }
        let sourceIDs = Set(claims.map(\.sourceID))
        guard sourceIDs.count > 1 else { return claims.first }
        let nonWorkspace = claims.filter { $0.sourceID != .workspace }
        if Set(nonWorkspace.map(\.sourceID)).count == 1 { return nonWorkspace.first }
        let simulatorClaims = claims.filter { $0.sourceID == .simulators }
        if !simulatorClaims.isEmpty,
           claims.allSatisfy({ $0.sourceID == .simulators || $0.sourceID == .xcode }) {
            return simulatorClaims.first
        }
        let dockerVirtualDisk = claims.first { $0.sourceID == .docker && $0.rootID.hasSuffix(".raw") }
        if let dockerVirtualDisk { return dockerVirtualDisk }
        return nil
    }
}

private struct StorageComponentKey: Hashable {
    let sourceID: StorageSourceID
    let rootID: String
    let modelAsset: StorageModelAsset?
    let category: String
    let risk: StorageRiskLevel
    let isProtected: Bool
}

private struct StorageComponentAccumulator {
    let rootDisplayName: String
    var allocatedBytes: UInt64 = 0
    var logicalBytes: UInt64 = 0
    var entryCount = 0
    var newestModificationDate: Date?
}

private struct SimulatorObjectKey: Hashable {
    let rootID: String
    let identifier: String
}

private struct StorageObjectAccumulator {
    var allocatedBytes: UInt64 = 0
    var logicalBytes: UInt64 = 0
    var entryCount = 0
    var risk: StorageRiskLevel = .rebuildableCache
    var isProtected = false
}

private struct StoragePathClassification {
    let category: String
    let risk: StorageRiskLevel
    let isProtected: Bool
}

private enum StoragePathClassifier {
    static func project(_ tool: StorageProjectTool) -> StoragePathClassification {
        switch tool {
        case .git: .init(category: "Git", risk: .protectedUserData, isProtected: true)
        case .node, .pods: .init(category: "依赖目录", risk: .environmentOrRuntime, isProtected: true)
        case .python: .init(category: "Python 环境", risk: .environmentOrRuntime, isProtected: true)
        default: .init(category: "构建产物", risk: .sharedOrExpensive, isProtected: true)
        }
    }

    static func classify(
        sourceID: StorageSourceID,
        root: StorageSourceRoot,
        relativePath: String
    ) -> StoragePathClassification {
        if sourceID == .lmStudio || sourceID == .huggingFace {
            return .init(category: "模型库", risk: .sharedOrExpensive, isProtected: true)
        }
        if root.id.contains(".observed.") && sourceID != .folders {
            return .init(category: root.defaultCategory, risk: .protectedUserData, isProtected: true)
        }
        let lower = relativePath.lowercased()
        let components = lower.split(separator: "/").map(String.init)
        let first = components.first ?? ""
        switch sourceID {
        case .chrome:
            if components.contains("code cache") { return .init(category: "代码缓存", risk: .rebuildableCache, isProtected: false) }
            if components.contains(where: { $0.contains("gpu") || $0.contains("shader") }) {
                return .init(category: "GPU 与着色器缓存", risk: .rebuildableCache, isProtected: false)
            }
            if components.contains("service worker") || components.contains("indexeddb") {
                return .init(category: "站点离线数据", risk: .sharedOrExpensive, isProtected: true)
            }
            if components.contains(where: { $0.contains("crash") }) {
                return .init(category: "崩溃报告", risk: .rebuildableCache, isProtected: false)
            }
            if components.contains(where: { $0 == "extensions" || $0 == "extension state" || $0 == "extension rules" }) {
                return .init(category: "扩展", risk: .protectedUserData, isProtected: true)
            }
            if components.contains(where: {
                $0 == "history" || $0 == "cookies" || $0 == "login data"
                    || $0 == "local storage" || $0 == "sessions" || $0 == "bookmarks"
            }) {
                return .init(category: "受保护浏览器数据", risk: .protectedUserData, isProtected: true)
            }
            if components.contains("cache") || root.id.hasSuffix(".cache") {
                return .init(category: "浏览器缓存", risk: .rebuildableCache, isProtected: false)
            }
            if first == "default" || first.hasPrefix("profile " ) {
                return .init(category: "浏览器档案数据", risk: .protectedUserData, isProtected: true)
            }
        case .go:
            if root.id.hasSuffix(".build-cache") {
                return .init(category: "构建缓存", risk: .rebuildableCache, isProtected: false)
            }
            if root.id.hasSuffix(".module-download-cache") {
                return .init(category: "模块下载缓存", risk: .rebuildableCache, isProtected: false)
            }
            if root.id.hasSuffix(".installed-tools") {
                return .init(category: "已安装工具", risk: .environmentOrRuntime, isProtected: true)
            }
            if lower == "cache/download"
                || lower.hasPrefix("cache/download/")
                || lower.contains("/cache/download/") {
                return .init(category: "模块下载缓存", risk: .rebuildableCache, isProtected: false)
            }
            return .init(category: "已解压模块", risk: .sharedOrExpensive, isProtected: false)
        case .npm:
            if first == "_cacache" { return .init(category: "内容寻址缓存", risk: .rebuildableCache, isProtected: false) }
            if first == "_npx" { return .init(category: "npx 临时安装", risk: .rebuildableCache, isProtected: false) }
            if first == "_logs" { return .init(category: "调试日志", risk: .rebuildableCache, isProtected: false) }
        case .pnpm:
            if components.contains("files") { return .init(category: "共享包内容", risk: .sharedOrExpensive, isProtected: false) }
            if components.contains("index") { return .init(category: "包索引元数据", risk: .rebuildableCache, isProtected: false) }
        case .bun:
            if root.id.hasSuffix(".global") { return .init(category: "全局包", risk: .environmentOrRuntime, isProtected: true) }
            if components.contains(where: { $0.hasSuffix(".npm") }) { return .init(category: "缓存包", risk: .rebuildableCache, isProtected: false) }
        case .pip:
            if first == "http" || first == "http-v2" { return .init(category: "HTTP 下载缓存", risk: .rebuildableCache, isProtected: false) }
            if first == "wheels" { return .init(category: "已构建 Wheel 缓存", risk: .rebuildableCache, isProtected: false) }
            if first == "selfcheck" { return .init(category: "索引检查元数据", risk: .rebuildableCache, isProtected: false) }
        case .xcode:
            if lower.contains("sourcepackages") { return .init(category: "源码包检出", risk: .sharedOrExpensive, isProtected: false) }
            if lower.contains("index.noindex") { return .init(category: "构建索引", risk: .rebuildableCache, isProtected: false) }
            if lower.contains("build/intermediates.noindex") { return .init(category: "构建中间产物", risk: .rebuildableCache, isProtected: false) }
            if lower.contains("build/products") { return .init(category: "构建产品", risk: .sharedOrExpensive, isProtected: false) }
            if root.id.contains("archives") { return .init(category: "归档", risk: .protectedUserData, isProtected: true) }
        case .vscode, .cursor:
            if root.id.hasSuffix(".cached-extension-vsixs") {
                return .init(category: "扩展安装包缓存", risk: .rebuildableCache, isProtected: false)
            }
            if root.id.hasSuffix(".logs") {
                return .init(category: "编辑器日志", risk: .rebuildableCache, isProtected: false)
            }
            if root.id.hasSuffix(".crash-reports") {
                return .init(category: "崩溃报告", risk: .rebuildableCache, isProtected: false)
            }
            if root.id.hasSuffix(".update-cache") {
                return .init(category: "更新缓存", risk: .rebuildableCache, isProtected: false)
            }
            if root.id.contains("cache") || root.id.contains("cached-") {
                let category = root.id.contains("gpu") || root.id.contains("dawn")
                    ? "图形缓存"
                    : "编辑器缓存"
                return .init(category: category, risk: .rebuildableCache, isProtected: false)
            }
            if root.id.hasSuffix(".extensions-and-cli") {
                if first == "extensions" {
                    return .init(category: "已安装扩展", risk: .environmentOrRuntime, isProtected: true)
                }
                return .init(category: "编辑器 CLI 与配置", risk: .protectedUserData, isProtected: true)
            }
            if components.contains("workspacestorage") {
                return .init(category: "工作区状态", risk: .protectedUserData, isProtected: true)
            }
            if first == "backups" || components.contains("history") {
                return .init(category: "本地历史与未保存备份", risk: .protectedUserData, isProtected: true)
            }
            if first == "user" {
                return .init(category: "用户设置与扩展状态", risk: .protectedUserData, isProtected: true)
            }
            if ["service worker", "webstorage", "local storage", "session storage", "blob_storage"]
                .contains(first) {
                return .init(category: "扩展与 Web 状态", risk: .protectedUserData, isProtected: true)
            }
            return .init(category: "编辑器状态数据", risk: .protectedUserData, isProtected: true)
        case .simulators:
            if root.id.contains("runtime") || lower.contains("profiles/runtimes") {
                return .init(category: "模拟器运行时", risk: .environmentOrRuntime, isProtected: true)
            }
            if (root.id.hasSuffix(".devices") || lower.contains("devices"))
                && lower.contains("data/containers") {
                return .init(category: "模拟器应用数据", risk: .protectedUserData, isProtected: true)
            }
            if root.id.hasSuffix(".devices") || lower.contains("devices") {
                return .init(category: "模拟器设备", risk: .environmentOrRuntime, isProtected: true)
            }
            if root.id.hasSuffix(".pending-deletion") {
                return .init(category: "模拟器待删除数据", risk: .rebuildableCache, isProtected: false)
            }
            if root.id.contains("cache") || lower.contains("caches") {
                return .init(
                    category: "模拟器缓存",
                    risk: .rebuildableCache,
                    isProtected: root.isProtected
                )
            }
        case .docker:
            let fileName = components.last ?? ""
            if root.kind == .file || fileName == "docker.raw" || fileName == "docker.qcow2" {
                return .init(category: "Docker 虚拟磁盘", risk: .environmentOrRuntime, isProtected: true)
            }
            if fileName.hasPrefix("docker.raw.") || fileName.hasPrefix("docker.qcow2.") {
                return .init(category: "Docker 磁盘维护副本", risk: .protectedUserData, isProtected: true)
            }
            if components.contains("log") || components.contains("logs") { return .init(category: "容器日志", risk: .sharedOrExpensive, isProtected: true) }
            return .init(category: "Docker Desktop 状态", risk: .environmentOrRuntime, isProtected: true)
        case .podman:
            if root.id.hasSuffix(".machines") { return .init(category: "Podman 虚拟机", risk: .environmentOrRuntime, isProtected: true) }
            if components.contains("overlay") { return .init(category: "镜像与容器层", risk: .environmentOrRuntime, isProtected: true) }
            if components.contains("volumes") { return .init(category: "命名卷", risk: .protectedUserData, isProtected: true) }
        default:
            break
        }
        return StoragePathClassification(
            category: root.defaultCategory,
            risk: root.defaultRisk,
            isProtected: root.isProtected
        )
    }
}

private extension UInt64 {
    func addingClamped(_ other: UInt64) -> UInt64 {
        let result = addingReportingOverflow(other)
        return result.overflow ? .max : result.partialValue
    }

    func multipliedClamped(by other: UInt64) -> UInt64 {
        let result = multipliedReportingOverflow(by: other)
        return result.overflow ? .max : result.partialValue
    }
}


/// Metadata only. A change to any directory entry updates its parent's ctime.
/// Never accept symlinks, other mounts, shared files, or partial traversals.
public struct StorageCacheAudit: Codable, Hashable, Sendable {
    private var count = 0
    private var stamp: UInt64 = 0
    private var device: dev_t?
    fileprivate var safe = true

    fileprivate mutating func record(_ info: stat) {
        let kind = info.st_mode & S_IFMT
        if device == nil { device = info.st_dev }
        guard device == info.st_dev, info.st_uid == geteuid(),
              kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1) else {
            safe = false
            return
        }
        count += 1
        stamp &+= info.st_ino &* 0x9e3779b97f4a7c15 ^ UInt64(bitPattern: info.st_size)
            ^ UInt64(truncatingIfNeeded: info.st_ctimespec.tv_sec) &* 1_000_000_000
            ^ UInt64(truncatingIfNeeded: info.st_ctimespec.tv_nsec)
    }

    public func matches(path: String) -> Bool {
        guard safe, count > 0 else { return false }
        var actual = StorageCacheAudit()
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        actual.record(info)
        var failed = false
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: nil, errorHandler: { _, _ in failed = true; return false }) else { return false }
        for case let file as URL in walker {
            guard !Task.isCancelled, actual.count < count, lstat(file.path, &info) == 0 else { return false }
            actual.record(info)
            if !actual.safe { return false }
        }
        return !failed && actual == self
    }
}


// A suspended root worker holds no cooperative executor thread. Production scans
// share this limiter, including overlapping source refreshes.
private actor StorageReadBudget {
    static let shared = StorageReadBudget()
    private var active: [String: Int] = [:]
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func acquire(_ key: String, limit: Int) async {
        if active[key, default: 0] < limit {
            active[key, default: 0] += 1
        } else {
            await withCheckedContinuation { waiters[key, default: []].append($0) }
        }
    }

    func release(_ key: String) {
        if waiters[key]?.isEmpty == false {
            waiters[key]?.removeFirst().resume()
            if waiters[key]?.isEmpty == true { waiters.removeValue(forKey: key) }
        } else if let count = active[key] {
            active[key] = count > 1 ? count - 1 : nil
        }
    }
}
