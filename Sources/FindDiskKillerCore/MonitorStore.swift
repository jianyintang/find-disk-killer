import Foundation
import Observation

@MainActor
@Observable
public final class MonitorStore {
    public let diskHealth = DiskHealthStore()
    public private(set) var points: [ThroughputPoint] = []
    public private(set) var systemPoints: [SystemResourcePoint] = []
    public private(set) var disks: [DiskActivity] = []
    public private(set) var volumes: [VolumeInfo] = []
    public private(set) var processes: [ProcessActivity] = []
    /// Lightweight publication token for views that cache process-derived layout.
    public private(set) var processSummaryRevision = 0
    public private(set) var systemLayerActivity: SystemLayerActivity?
    public private(set) var health: MonitorHealth = .starting
    public private(set) var isCollecting = false
    public private(set) var startedAt: Date?
    public private(set) var lastUpdatedAt: Date?
    public private(set) var lastError: String?
    public private(set) var visibleProcessCount = 0
    public private(set) var activeApplicationCount = 0
    public private(set) var isDiskAvailable = false
    public private(set) var isSystemCPUAvailable = false
    public private(set) var cpuCoreUsages: [CPUCoreUsage] = []
    public private(set) var isSystemNetworkAvailable = false
    public private(set) var isSystemMemoryAvailable = false
    public private(set) var systemMemory: SystemMemorySnapshot?
    public private(set) var isProcessNetworkAvailable = false
    public private(set) var isProcessWriteAttributionAvailable = false
    public private(set) var selectedCoverage: Double = 0
    public var selectedRange: SampleRange = .minute {
        didSet {
            guard selectedRange != oldValue else { return }
            scheduleProcessSummaryRebuild(
                at: lastUpdatedAt ?? Date(),
                priority: .userInitiated
            )
        }
    }
    /// Changes even if a stop and restart occur within one run-loop turn.
    public private(set) var monitoringEpoch = 0
    public private(set) var sampleRevision = 0
    public private(set) var processSummaryDate: Date?
    public private(set) var processSummaryRange: SampleRange?
    @ObservationIgnored private var orderedSamples = true
    private var leaders = ProcessLeaders()
    private var rates = RecentRates()

    public static let defaultSamplingInterval: TimeInterval = 3
    public static let samplingIntervalRange: ClosedRange<TimeInterval> = 1...60
    public private(set) var samplingInterval = defaultSamplingInterval

    public static let elevatedDeviceWriteRate = 20_000_000.0
    private static let elevatedProcessWriteRate = 5_000_000.0

    public var currentReadRate: Double { rates.read }
    public var currentWriteRate: Double { rates.write }
    public var currentAttributedProcessWriteRate: Double { rates.attributedWrite }
    public var currentUnattributedWriteRate: Double {
        guard isDiskAvailable, isProcessWriteAttributionAvailable else { return 0 }
        return max(0, currentWriteRate - currentAttributedProcessWriteRate)
    }
    public var currentProcessWriteCoverage: Double? {
        guard isDiskAvailable, isProcessWriteAttributionAvailable else { return nil }
        guard currentWriteRate > 0 else { return 1 }
        return min(1, currentAttributedProcessWriteRate / currentWriteRate)
    }
    public var currentCPUPercent: Double { rates.cpu }
    public var currentNetworkReceiveRate: Double { rates.receive }
    public var currentNetworkSendRate: Double { rates.send }
    public var currentMemoryUsedBytes: UInt64 {
        systemMemory?.usedBytes ?? 0
    }
    public var topWriter: ProcessActivity? { leaders.write }
    public var topCPUProcess: ProcessActivity? { leaders.cpu }
    public var topNetworkProcess: ProcessActivity? { leaders.network }

    private struct ProcessLeaders: Sendable {
        var write: ProcessActivity?
        var cpu: ProcessActivity?
        var network: ProcessActivity?

        init(_ processes: [ProcessActivity] = []) {
            for app in processes {
                if !app.currentUnavailableMetrics.contains(.write),
                   app.currentWriteBytesPerSecond > (write?.currentWriteBytesPerSecond ?? -.infinity) { write = app }
                if !app.currentUnavailableMetrics.contains(.cpu),
                   app.currentCPUPercent > (cpu?.currentCPUPercent ?? -.infinity) { cpu = app }
                if app.isNetworkAvailable, network.map({
                    $0.currentNetworkReceiveBytesPerSecond + $0.currentNetworkSendBytesPerSecond
                        < app.currentNetworkReceiveBytesPerSecond + app.currentNetworkSendBytesPerSecond
                }) ?? true { network = app }
            }
        }
    }

    private struct RecentRates: Equatable {
        var read = 0.0, write = 0.0, cpu = 0.0, receive = 0.0, send = 0.0, attributedWrite = 0.0
    }

    private func publishRecentRates(at date: Date) {
        let disk = recentWindow(points, endingAt: date, ordered: orderedSamples, timestamp: \.timestamp)
        let system = recentWindow(systemPoints, endingAt: date, ordered: orderedSamples, timestamp: \.timestamp)
        func average<P>(_ slice: ArraySlice<P>, duration: KeyPath<P, Double>,
                        timestamp: KeyPath<P, Date>, value: KeyPath<P, Double?>) -> Double {
            timeWeightedAverage(slice.compactMap { point in
                point[keyPath: value].map {
                    TimedRate(timestamp: point[keyPath: timestamp], duration: point[keyPath: duration], value: $0)
                }
            }, endingAt: date)
        }
        let next = RecentRates(
            read: average(disk, duration: \.sampleDuration, timestamp: \.timestamp, value: \.readBytesPerSecond),
            write: average(disk, duration: \.sampleDuration, timestamp: \.timestamp, value: \.writeBytesPerSecond),
            cpu: average(system, duration: \.sampleDuration, timestamp: \.timestamp, value: \.cpuPercent),
            receive: average(system, duration: \.sampleDuration, timestamp: \.timestamp, value: \.networkReceiveBytesPerSecond),
            send: average(system, duration: \.sampleDuration, timestamp: \.timestamp, value: \.networkSendBytesPerSecond),
            attributedWrite: recentProcessWriteAverage()
        )
        if next != rates { rates = next }
    }

    private struct ProcessKey: Hashable, Sendable {
        let pid: Int32
        let startAbstime: UInt64
    }

    private struct ProcessTotals {
        let cpuTimeNanoseconds: UInt64?
        let read: UInt64?
        let written: UInt64?
        let networkReceived: UInt64?
        let networkSent: UInt64?
    }

    private struct CachedProcessClassification: Sendable {
        let name: String
        let path: String
        let classification: ProcessClassifier.Classification
        let bundleIdentifier: String?
    }

    private struct SystemTotals {
        let cpuUser: UInt64
        let cpuSystem: UInt64
        let cpuNice: UInt64
        let cpuIdle: UInt64
    }

    private struct NetworkInterfaceTotals {
        let received: UInt64
        let sent: UInt64
    }

    @ObservationIgnored private var review = DiskReviewBuffer()
    public private(set) var reviewGeneration = 0
    @ObservationIgnored private var space = SpaceBuffer()
    @ObservationIgnored private var spaceObservers: Set<UUID> = []
    var isObservingSpace: Bool { !spaceObservers.isEmpty }

    public func observeSpace(_ observer: UUID, enabled: Bool) {
        if enabled { spaceObservers.insert(observer) }
        else {
            spaceObservers.remove(observer)
            if spaceObservers.isEmpty { space.interrupt() }
        }
    }

    public struct InspectionTarget: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let appBundlePath: String?
        public let sessions: [ProcessSession]
    }

    /// Include inactive but still running applications outside the activity leaderboard.
    public func inspectionTargets(matching query: String) async -> [InspectionTarget] {
        let metadata = groupMetadata
        let worker = Task.detached(priority: .userInitiated) {
            var choices: [InspectionTarget] = []
            for (id, item) in metadata {
                if Task.isCancelled { return [InspectionTarget]() }
                guard !item.sessions.isEmpty, query.isEmpty || item.name.localizedStandardContains(query) else { continue }
                choices.append(InspectionTarget(id: id, name: item.name, appBundlePath: item.appBundlePath,
                                               sessions: item.sessions.sorted { $0.pid < $1.pid }))
            }
            return choices.sorted { left, right in
                let order = left.name.localizedStandardCompare(right.name)
                return order == .orderedSame ? left.id < right.id : order == .orderedAscending
            }
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    public func inspectionSessions(for target: InspectionTarget) -> [ProcessSession] {
        guard let sessions = groupMetadata[target.id]?.sessions, !sessions.isEmpty else { return target.sessions }
        return sessions.sorted { $0.pid < $1.pid }
    }

    public func diskReview(range: DiskReviewRange, includeSpace: Bool = false) -> DiskReview {
        let end = lastUpdatedAt ?? Date()
        let cutoff = range.start(endingAt: end)
        return review.snapshot(since: cutoff, end: end, volumes: includeSpace ? space.snapshot(since: cutoff) : [])
    }

    // Attach only already observed intervals when freezing a non-space plot.
    // Never start volume collection or add samples beyond that plot's end.
    public func includingSpace(in report: DiskReview, range: DiskReviewRange) -> DiskReview {
        guard !range.isHistory, report.volumes.isEmpty, report.end == lastUpdatedAt else { return report }
        return DiskReview(devices: report.devices, totals: report.totals, samples: report.samples, end: report.end,
                          unresolved: report.unresolved, volumes: space.snapshot(since: range.start(endingAt: report.end)))
    }

    public func concurrentWriters(in intervals: [DiskInterval]) async -> [ConcurrentWriter] {
        let history = groupHistory, metadata = groupMetadata
        let worker = Task.detached(priority: .userInitiated) {
            let dates = Set(intervals.map(\.end))
            var totals: [String: (String, UInt64)] = [:]
            for (id, points) in history {
                if Task.isCancelled { break }
                guard let name = metadata[id]?.name else { continue }
                let bytes = points.reversed().prefix { $0.timestamp >= (intervals.first?.end ?? .distantFuture) }
                    .reduce(UInt64(0)) { sum, point in
                        guard dates.contains(point.timestamp), !point.unavailableMetrics.contains(.write) else { return sum }
                        return Self.addingClamped(sum, point.bytesWritten)
                    }
                if bytes > 0 { totals[id] = (name, bytes) }
            }
            return ConcurrentWriter.leaders(totals)
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    private struct DiskTotals {
        let bsdName: String
        let physical: Bool
        let read: UInt64
        let written: UInt64
        let readOperations: UInt64
        let writeOperations: UInt64
        let hasOperationCounts: Bool
    }

    private struct DiskWindowSample {
        let timestamp: Date
        let duration: TimeInterval
        let bytesRead: UInt64
        let bytesWritten: UInt64
        let readOperations: UInt64
        let writeOperations: UInt64
        let hasOperationCounts: Bool
    }

    private struct GroupMetadata: Sendable {
        var name: String
        var path: String
        var appBundlePath: String?
        var bundleIdentifier: String?
        var historyIdentity: String
        var pids: Set<Int32>
        var sessions: Set<ProcessSession>
        var brand: ProcessBrand?
        var brandIsVerified: Bool
        var lastActivity: Date
    }

    private struct ProcessRateSample: Sendable {
        let timestamp: Date
        let duration: TimeInterval
        let bytesRead: UInt64
        let bytesWritten: UInt64
        let cpuTimeNanoseconds: UInt64
        let networkBytesReceived: UInt64
        let networkBytesSent: UInt64
        let memoryBytes: UInt64
        let networkAvailable: Bool
        let unavailableMetrics: HistoryApplicationMetricSet
    }

    private struct ProcessWriteTotalSample {
        let timestamp: Date
        let duration: TimeInterval
        let bytesWritten: UInt64
        let hasBaseline: Bool
    }

    private struct ProcessIngestResult {
        let applications: [HistoryApplicationSample]
        let cpuTimeNanoseconds: UInt64?
        let bytesWritten: UInt64?
        let networkBytesReceived: UInt64?
        let networkBytesSent: UInt64?
    }

    private struct SystemLayerSample: Sendable {
        let timestamp: Date
        let duration: TimeInterval
        let cpuPercent: Double?
        let bytesWritten: UInt64?
        let networkBytesReceived: UInt64?
        let networkBytesSent: UInt64?
    }

    private struct GroupRates: Sendable {
        var read = 0.0
        var write = 0.0
        var cpu = 0.0
        var networkReceived = 0.0
        var networkSent = 0.0
        var memory: UInt64 = 0
        var networkAvailable = false
    }

    private var priorProcesses: [ProcessKey: ProcessTotals] = [:]
    private var processClassifications: [ProcessKey: CachedProcessClassification] = [:]
    private var counterBaselineGeneration = 0
    private var priorDisks: [UInt64: DiskTotals] = [:]
    private var recentDiskSamples: [UInt64: [DiskWindowSample]] = [:]
    private var priorUptime: TimeInterval?
    private var priorSystemTotals: SystemTotals?
    private var priorCPUCoreTotals: [UInt32: SystemTotals] = [:]
    private var priorNetworkInterfaces: [UInt32: NetworkInterfaceTotals] = [:]
    private var diskSegment = 0
    private var diskWasAvailable = false
    private var cpuSegment = 0
    private var cpuWasAvailable = false
    private var networkSegment = 0
    private var networkWasAvailable = false
    private var memorySegment = 0
    private var memoryWasAvailable = false
    private var groupHistory: [String: [ProcessRateSample]] = [:]
    private var processWriteTotals: [ProcessWriteTotalSample] = []
    private var systemLayerHistory: [SystemLayerSample] = []
    private var groupMetadata: [String: GroupMetadata] = [:]
    private var elevatedSince: Date?
    private var samplingTask: Task<Void, Never>?
    private var processSummaryTask: Task<Void, Never>?
    private var processSummaryGeneration = 0
    private var lastHistoryTrimAt: Date?
    public var diskTraceSnapshotHandler: (@MainActor (SystemSnapshot) -> Void)?
    private var historyRecorder: HistoryRecorder?
    private var historyRecordingTask: Task<Void, Never>?
    private let sampleProvider: @Sendable (Bool) async -> SystemSnapshot
    private let historyIdentityProvider: any HistoryIdentityProviding
    private let logicalProcessorCount: Int

    public init(historyRecorder: HistoryRecorder? = nil) {
        self.historyRecorder = historyRecorder
        sampleProvider = { space in await SystemSampler.shared.collect(includeSpace: space) }
        historyIdentityProvider = HistoryIdentityProvider.shared
        logicalProcessorCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
    }

    init(
        historyRecorder: HistoryRecorder? = nil,
        sampleProvider: @escaping @Sendable () async -> SystemSnapshot,
        historyIdentityProvider: any HistoryIdentityProviding = HistoryIdentityProvider.shared,
        logicalProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount
    ) {
        self.historyRecorder = historyRecorder
        self.sampleProvider = { _ in await sampleProvider() }
        self.historyIdentityProvider = historyIdentityProvider
        self.logicalProcessorCount = max(1, logicalProcessorCount)
    }

    public func attachHistoryRecorder(_ recorder: HistoryRecorder) {
        historyRecorder = recorder
    }

    public func start() {
        guard samplingTask == nil else { return }
        isCollecting = true
        health = .starting
        startedAt = startedAt ?? Date()

        startSamplingLoop()
    }

    public func setSamplingInterval(_ interval: TimeInterval) {
        let normalized = Self.normalizedSamplingInterval(interval)
        guard normalized != samplingInterval else { return }
        samplingInterval = normalized
        guard samplingTask != nil else { return }
        samplingTask?.cancel()
        samplingTask = nil
        startSamplingLoop()
    }

    public static func normalizedSamplingInterval(_ interval: TimeInterval) -> TimeInterval {
        guard interval.isFinite else { return defaultSamplingInterval }
        return min(
            samplingIntervalRange.upperBound,
            max(samplingIntervalRange.lowerBound, interval.rounded())
        )
    }

    private func startSamplingLoop() {
        let sampleProvider = self.sampleProvider
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                let baselineGeneration = self?.counterBaselineGeneration
                let snapshot = await sampleProvider(self?.isObservingSpace == true)
                guard !Task.isCancelled else { return }
                guard let cached = self?.processClassifications else { return }
                let worker = Task.detached(priority: .utility) {
                    try Self.classifications(for: snapshot.processes, cached: cached)
                }
                let prepared: [ProcessKey: CachedProcessClassification]
                do {
                    prepared = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: {
                        worker.cancel()
                    }
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                guard self?.counterBaselineGeneration == baselineGeneration else { continue }
                self?.processClassifications = prepared
                self?.ingest(snapshot)
                let interval = self?.samplingInterval ?? Self.defaultSamplingInterval
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    nonisolated private static func classifications(
        for counters: [RawProcessCounter],
        cached: [ProcessKey: CachedProcessClassification]
    ) throws -> [ProcessKey: CachedProcessClassification] {
        var resolved: [ProcessKey: CachedProcessClassification] = [:]
        resolved.reserveCapacity(counters.count)
        for counter in counters {
            try Task.checkCancellation()
            let key = ProcessKey(pid: counter.pid, startAbstime: counter.startAbstime)
            if let existing = cached[key], existing.name == counter.name, existing.path == counter.path {
                resolved[key] = existing
            } else {
                resolved[key] = classification(for: counter)
            }
        }
        return resolved
    }

    nonisolated private static func classification(for counter: RawProcessCounter) -> CachedProcessClassification {
        let classification = ProcessClassifier.classify(name: counter.name, executablePath: counter.path)
        return CachedProcessClassification(
            name: counter.name,
            path: counter.path,
            classification: classification,
            bundleIdentifier: classification.appBundlePath.flatMap { Bundle(path: $0)?.bundleIdentifier }
        )
    }

    public func stop() {
        samplingTask?.cancel()
        samplingTask = nil
        processSummaryTask?.cancel()
        processSummaryTask = nil
        isCollecting = false
        health = .stopped
        resetCounterBaselines()
        enqueueHistoryFlush()
    }

    public func restart() {
        stop()
        start()
    }

    public func resetCounterBaselines() {
        monitoringEpoch &+= 1
        rates = RecentRates()
        leaders = ProcessLeaders()
        processSummaryDate = nil
        processSummaryRange = nil
        processSummaryGeneration &+= 1
        processSummaryTask?.cancel()
        processSummaryRevision &+= 1
        space.interrupt()
        counterBaselineGeneration &+= 1
        priorProcesses.removeAll(keepingCapacity: true)
        processClassifications.removeAll(keepingCapacity: true)
        priorDisks.removeAll(keepingCapacity: true)
        recentDiskSamples.removeAll(keepingCapacity: true)
        processWriteTotals.removeAll(keepingCapacity: true)
        systemLayerHistory.removeAll(keepingCapacity: true)
        priorUptime = nil
        priorSystemTotals = nil
        priorCPUCoreTotals.removeAll(keepingCapacity: true)
        cpuCoreUsages.removeAll(keepingCapacity: true)
        priorNetworkInterfaces.removeAll(keepingCapacity: true)
        diskWasAvailable = false
        cpuWasAvailable = false
        networkWasAvailable = false
        memoryWasAvailable = false
        isDiskAvailable = false
        isSystemCPUAvailable = false
        isSystemNetworkAvailable = false
        isSystemMemoryAvailable = false
        systemMemory = nil
        isProcessNetworkAvailable = false
        isProcessWriteAttributionAvailable = false
        systemLayerActivity = nil
    }

    public func flushHistory() async {
        let pending = historyRecordingTask
        await pending?.value
        guard !Task.isCancelled else { return }
        await historyRecorder?.flush()
    }

    public func clearHistory() {
        processSummaryTask?.cancel()
        processSummaryTask = nil
        processSummaryGeneration += 1

        monitoringEpoch &+= 1
        sampleRevision &+= 1
        processSummaryRevision &+= 1
        processSummaryDate = nil
        processSummaryRange = nil
        rates = RecentRates()
        leaders = ProcessLeaders()
        orderedSamples = true
        points.removeAll(keepingCapacity: true)
        systemPoints.removeAll(keepingCapacity: true)
        disks.removeAll(keepingCapacity: true)
        priorDisks.removeAll(keepingCapacity: true)
        review = DiskReviewBuffer()
        space = SpaceBuffer()
        reviewGeneration &+= 1
        recentDiskSamples.removeAll(keepingCapacity: true)
        groupHistory.removeAll(keepingCapacity: true)
        processWriteTotals.removeAll(keepingCapacity: true)
        systemLayerHistory.removeAll(keepingCapacity: true)
        groupMetadata.removeAll(keepingCapacity: true)
        processes.removeAll(keepingCapacity: true)
        systemLayerActivity = nil
        selectedCoverage = 0
        visibleProcessCount = 0
        activeApplicationCount = 0
        isDiskAvailable = false
        isSystemCPUAvailable = false
        cpuCoreUsages.removeAll(keepingCapacity: true)
        priorCPUCoreTotals.removeAll(keepingCapacity: true)
        isSystemNetworkAvailable = false
        isSystemMemoryAvailable = false
        systemMemory = nil
        isProcessNetworkAvailable = false
        isProcessWriteAttributionAvailable = false
        startedAt = isCollecting ? Date() : nil
        lastUpdatedAt = nil
        lastError = nil
        lastHistoryTrimAt = nil
        elevatedSince = nil
        if isCollecting {
            health = .starting
        }
    }

    func ingest(_ snapshot: SystemSnapshot) {
        diskTraceSnapshotHandler?(snapshot)
        let hasPriorSample = priorUptime != nil
        let duration = max(0.1, snapshot.uptime - (priorUptime ?? snapshot.uptime))
        priorUptime = snapshot.uptime
        if let prior = points.last?.timestamp, snapshot.date < prior { orderedSamples = false }
        let reviewStart = lastUpdatedAt ?? snapshot.date
        if let previous = lastUpdatedAt {
            let wallTime = snapshot.date.timeIntervalSince(previous)
            if wallTime <= 0 || duration > max(10, samplingInterval * 3) || abs(wallTime - duration) > 2 {
                priorDisks.removeAll(keepingCapacity: true)
                recentDiskSamples.removeAll(keepingCapacity: true)
                if wallTime <= 0 { review = DiskReviewBuffer(); space = SpaceBuffer(); reviewGeneration &+= 1 }
            }
        }
        lastUpdatedAt = snapshot.date
        if (!snapshot.volumes.isEmpty || volumes.isEmpty), volumes != snapshot.volumes {
            volumes = snapshot.volumes
        }
        let processCount = snapshot.processes.count
        if visibleProcessCount != processCount {
            visibleProcessCount = processCount
        }
        if isProcessNetworkAvailable != snapshot.processNetworkAvailable {
            isProcessNetworkAvailable = snapshot.processNetworkAvailable
        }

        let diskHistory = ingestDisks(snapshot.disks, volumes: snapshot.volumeSamples, from: reviewStart, at: snapshot.date, duration: duration)
        let systemHistory = ingestSystem(snapshot, duration: duration)
        let processResult = ingestProcesses(
            snapshot.processes,
            at: snapshot.date,
            duration: duration,
            hasBaseline: hasPriorSample
        )
        ingestSystemLayer(
            at: snapshot.date,
            duration: duration,
            hasBaseline: hasPriorSample,
            diskBytesWritten: isDiskAvailable ? diskHistory.write : nil,
            systemCPUPercent: systemHistory.cpuPercent,
            systemNetworkReceived: isSystemNetworkAvailable ? systemHistory.networkReceive : nil,
            systemNetworkSent: isSystemNetworkAvailable ? systemHistory.networkSend : nil,
            processes: processResult
        )
        trimHistoryIfNeeded(at: snapshot.date)
        publishRecentRates(at: snapshot.date)
        sampleRevision &+= 1
        scheduleProcessSummaryRebuild(at: snapshot.date, priority: .utility)
        updateHealth(at: snapshot.date)

        if case .starting = health, points.count >= 2 {
            health = .normal
        }

        if hasPriorSample, let historyRecorder {
            let historySample = HistorySample(
                timestamp: snapshot.date,
                duration: duration,
                diskReadBytes: diskHistory.read,
                diskWriteBytes: diskHistory.write,
                diskStatsAvailable: isDiskAvailable,
                cpuPercent: systemHistory.cpuPercent,
                networkReceiveBytes: systemHistory.networkReceive,
                networkSendBytes: systemHistory.networkSend,
                networkStatsAvailable: isSystemNetworkAvailable,
                applications: processResult.applications,
                devices: diskHistory.devices
            )
            let pending = historyRecordingTask
            let generation = historyRecorder.generation
            let volumes = snapshot.volumes, disks = snapshot.disks, uptime = snapshot.uptime
            historyRecordingTask = Task {
                await pending?.value
                await historyRecorder.recordMonitoring(historySample, uptime: uptime, volumes: volumes,
                                                       disks: disks, generation: generation)
            }
        }
    }

    private func enqueueHistoryFlush() {
        guard let historyRecorder else { return }
        let pending = historyRecordingTask
        historyRecordingTask = Task {
            await pending?.value
            await historyRecorder.stopMonitoring()
        }
    }

    private func ingestSystem(
        _ snapshot: SystemSnapshot,
        duration: TimeInterval
    ) -> (
        cpuPercent: Double?,
        networkReceive: UInt64,
        networkSend: UInt64
    ) {
        let current = SystemTotals(
            cpuUser: snapshot.cpuUserTicks,
            cpuSystem: snapshot.cpuSystemTicks,
            cpuNice: snapshot.cpuNiceTicks,
            cpuIdle: snapshot.cpuIdleTicks
        )

        var cpuPercent: Double?
        if snapshot.cpuStatsAvailable, let prior = priorSystemTotals {
            let activeTicks = safeDelta(current.cpuUser, prior.cpuUser)
                + safeDelta(current.cpuSystem, prior.cpuSystem)
                + safeDelta(current.cpuNice, prior.cpuNice)
            let idleTicks = safeDelta(current.cpuIdle, prior.cpuIdle)
            let totalTicks = activeTicks + idleTicks
            if totalTicks > 0 {
                cpuPercent = Double(activeTicks) / Double(totalTicks) * 100
            }
        }
        if snapshot.cpuStatsAvailable {
            priorSystemTotals = current
        } else {
            priorSystemTotals = nil
        }
        isSystemCPUAvailable = cpuPercent != nil
        if isSystemCPUAvailable, !cpuWasAvailable {
            cpuSegment += 1
        }
        cpuWasAvailable = isSystemCPUAvailable

        let currentCoreTotals = Dictionary(uniqueKeysWithValues: snapshot.cpuCores.map { core in
            (
                core.index,
                SystemTotals(
                    cpuUser: core.userTicks,
                    cpuSystem: core.systemTicks,
                    cpuNice: core.niceTicks,
                    cpuIdle: core.idleTicks
                )
            )
        })
        cpuCoreUsages = snapshot.cpuCores.sorted { $0.index < $1.index }.compactMap { core in
            guard let currentCore = currentCoreTotals[core.index],
                  let priorCore = priorCPUCoreTotals[core.index]
            else { return nil }
            let activeTicks = safeDelta(currentCore.cpuUser, priorCore.cpuUser)
                + safeDelta(currentCore.cpuSystem, priorCore.cpuSystem)
                + safeDelta(currentCore.cpuNice, priorCore.cpuNice)
            let idleTicks = safeDelta(currentCore.cpuIdle, priorCore.cpuIdle)
            let totalTicks = activeTicks + idleTicks
            guard totalTicks > 0 else { return nil }
            return CPUCoreUsage(
                index: core.index,
                percent: min(100, max(0, Double(activeTicks) / Double(totalTicks) * 100))
            )
        }
        priorCPUCoreTotals = currentCoreTotals

        var receiveRate: Double?
        var sendRate: Double?
        var receivedDeltaForHistory: UInt64 = 0
        var sentDeltaForHistory: UInt64 = 0
        if snapshot.networkInterfacesAvailable {
            var receivedDelta: UInt64 = 0
            var sentDelta: UInt64 = 0
            var matchedInterfaceCount = 0
            for interface in snapshot.networkInterfaces {
                guard let previous = priorNetworkInterfaces[interface.index] else { continue }
                matchedInterfaceCount += 1
                receivedDelta += safeDelta(interface.bytesReceived, previous.received)
                sentDelta += safeDelta(interface.bytesSent, previous.sent)
            }
            priorNetworkInterfaces = Dictionary(uniqueKeysWithValues: snapshot.networkInterfaces.map {
                ($0.index, NetworkInterfaceTotals(received: $0.bytesReceived, sent: $0.bytesSent))
            })
            if matchedInterfaceCount > 0 {
                receivedDeltaForHistory = receivedDelta
                sentDeltaForHistory = sentDelta
                receiveRate = Double(receivedDelta) / duration
                sendRate = Double(sentDelta) / duration
            }
        } else {
            priorNetworkInterfaces.removeAll(keepingCapacity: true)
        }
        isSystemNetworkAvailable = receiveRate != nil && sendRate != nil
        if isSystemNetworkAvailable, !networkWasAvailable {
            networkSegment += 1
        }
        networkWasAvailable = isSystemNetworkAvailable

        systemMemory = snapshot.memory
        isSystemMemoryAvailable = snapshot.memory != nil
        if isSystemMemoryAvailable, !memoryWasAvailable {
            memorySegment += 1
        }
        memoryWasAvailable = isSystemMemoryAvailable

        systemPoints.append(SystemResourcePoint(
            timestamp: snapshot.date,
            sampleDuration: duration,
            cpuPercent: cpuPercent,
            cpuSegment: cpuSegment,
            networkReceiveBytesPerSecond: receiveRate,
            networkSendBytesPerSecond: sendRate,
            networkSegment: networkSegment,
            memoryUsedBytes: snapshot.memory?.usedBytes,
            memoryCompressedBytes: snapshot.memory?.compressedBytes,
            memorySegment: memorySegment
        ))
        if systemPoints.count > 3_600 {
            systemPoints.removeFirst(systemPoints.count - 3_600)
        }
        return (cpuPercent, receivedDeltaForHistory, sentDeltaForHistory)
    }

    private func ingestDisks(
        _ counters: [RawDiskCounter], volumes: [VolumeSample],
        from start: Date,
        at date: Date,
        duration: TimeInterval
    ) -> (read: UInt64, write: UInt64, devices: [HistoryDeviceSample]) {
        var diskRows: [DiskActivity] = []
        var totalReadRate = 0.0
        var totalWriteRate = 0.0
        var hasPhysicalSample = false
        var totalReadBytes: UInt64 = 0
        var totalWriteBytes: UInt64 = 0
        var historyDevices: [HistoryDeviceSample] = []
        var matched: [UInt64: (String, DiskInterval)] = [:]
        var totalReads: UInt64 = 0, totalWrites: UInt64 = 0
        var allCounts = true
        let present = Set(counters.map(\.registryID))
        priorDisks = priorDisks.filter { present.contains($0.key) }
        recentDiskSamples = recentDiskSamples.filter { present.contains($0.key) }

        for counter in counters {
            let current = DiskTotals(
                bsdName: counter.bsdName, physical: counter.isPhysical,
                read: counter.bytesRead,
                written: counter.bytesWritten,
                readOperations: counter.readOperations,
                writeOperations: counter.writeOperations, hasOperationCounts: counter.hasOperationCounts
            )
            defer { priorDisks[counter.registryID] = current }
            guard let prior = priorDisks[counter.registryID], prior.bsdName == counter.bsdName,
                  prior.physical == counter.isPhysical, counter.bytesRead >= prior.read,
                  counter.bytesWritten >= prior.written else {
                recentDiskSamples[counter.registryID] = nil
                continue
            }

            let readDelta = safeDelta(counter.bytesRead, prior.read)
            let writeDelta = safeDelta(counter.bytesWritten, prior.written)
            let valid = prior.hasOperationCounts && counter.hasOperationCounts
                && counter.readOperations >= prior.readOperations && counter.writeOperations >= prior.writeOperations
            let readOperations = valid ? counter.readOperations - prior.readOperations : 0
            let writeOperations = valid ? counter.writeOperations - prior.writeOperations : 0
            let readRate = Double(readDelta) / duration
            let writeRate = Double(writeDelta) / duration

            var recent = recentDiskSamples[counter.registryID, default: []]
            recent.append(DiskWindowSample(
                timestamp: date,
                duration: duration,
                bytesRead: readDelta,
                bytesWritten: writeDelta,
                readOperations: readOperations,
                writeOperations: writeOperations, hasOperationCounts: valid
            ))
            recent.removeAll { $0.timestamp < date.addingTimeInterval(-5) }
            recentDiskSamples[counter.registryID] = recent

            if counter.isPhysical {
                hasPhysicalSample = true
                totalReadRate += readRate
                totalWriteRate += writeRate
                totalReadBytes = Self.addingClamped(totalReadBytes, readDelta)
                totalWriteBytes = Self.addingClamped(totalWriteBytes, writeDelta)
                let identity = historyIdentityProvider.deviceIdentity(registryID: counter.registryID, bsdName: counter.bsdName)
                allCounts = allCounts && valid
                totalReads = Self.addingClamped(totalReads, readOperations)
                totalWrites = Self.addingClamped(totalWrites, writeOperations)
                let row = DiskInterval(start: start, end: date, read: readDelta, write: writeDelta,
                                       readOperations: valid ? readOperations : nil, writeOperations: valid ? writeOperations : nil,
                                       observedSeconds: duration)
                if !volumes.isEmpty { matched[counter.registryID] = (identity, row) }
                review.append(row, for: ReviewDevice(id: identity, name: counter.name, bsdName: counter.bsdName, lastSeen: date))
                historyDevices.append(HistoryDeviceSample(
                    identity: identity,
                    name: counter.name,
                    readBytes: readDelta,
                    writeBytes: writeDelta
                ))
            }
            diskRows.append(DiskActivity(
                id: counter.registryID,
                name: counter.name,
                readBytesPerSecond: diskWindowAverage(recent, endingAt: date) {
                    Double($0.bytesRead) / max(0.1, $0.duration)
                },
                writeBytesPerSecond: diskWindowAverage(recent, endingAt: date) {
                    Double($0.bytesWritten) / max(0.1, $0.duration)
                },
                readOperationsPerSecond: diskWindowAverage(recent, endingAt: date) {
                    Double($0.readOperations) / max(0.1, $0.duration)
                },
                writeOperationsPerSecond: diskWindowAverage(recent, endingAt: date) {
                    Double($0.writeOperations) / max(0.1, $0.duration)
                },
                capacity: counter.capacity,
                bsdName: counter.bsdName,
                isPhysical: counter.isPhysical, hasOperationCounts: recent.allSatisfy(\.hasOperationCounts)
            ))
        }

        if isObservingSpace { space.record(volumes, at: date, devices: matched) }
        else { space.expire(at: date) }
        if hasPhysicalSample {
            review.append(DiskInterval(start: start, end: date, read: totalReadBytes, write: totalWriteBytes,
                                       readOperations: allCounts ? totalReads : nil, writeOperations: allCounts ? totalWrites : nil,
                                       observedSeconds: duration))
        }
        disks = diskRows.sorted { $0.writeBytesPerSecond > $1.writeBytesPerSecond }
        isDiskAvailable = hasPhysicalSample
        if isDiskAvailable, !diskWasAvailable {
            diskSegment += 1
        }
        diskWasAvailable = isDiskAvailable
        points.append(ThroughputPoint(
            timestamp: date,
            sampleDuration: duration,
            readBytesPerSecond: hasPhysicalSample ? totalReadRate : nil,
            writeBytesPerSecond: hasPhysicalSample ? totalWriteRate : nil,
            segment: diskSegment
        ))
        if points.count > 3_600 {
            points.removeFirst(points.count - 3_600)
        }
        return (totalReadBytes, totalWriteBytes, historyDevices)
    }

    private func ingestProcesses(
        _ counters: [RawProcessCounter],
        at date: Date,
        duration: TimeInterval,
        hasBaseline: Bool
    ) -> ProcessIngestResult {
        var groupedDeltas: [String: (
            read: UInt64,
            written: UInt64,
            cpu: UInt64,
            networkReceived: UInt64,
            networkSent: UInt64,
            memory: UInt64,
            networkAvailable: Bool,
            unavailableMetrics: HistoryApplicationMetricSet
        )] = [:]
        var liveKeys: Set<ProcessKey> = []
        var livePIDsByGroup: [String: Set<Int32>] = [:]
        var liveSessionsByGroup: [String: Set<ProcessSession>] = [:]
        for counter in counters {
            let key = ProcessKey(pid: counter.pid, startAbstime: counter.startAbstime)
            liveKeys.insert(key)
            let current = ProcessTotals(
                cpuTimeNanoseconds: Self.validProcessCounter(counter.cpuTimeNanoseconds),
                read: Self.validProcessCounter(counter.bytesRead),
                written: Self.validProcessCounter(counter.bytesWritten),
                networkReceived: counter.networkBytesReceived.flatMap(Self.validProcessCounter),
                networkSent: counter.networkBytesSent.flatMap(Self.validProcessCounter)
            )
            let prior = priorProcesses[key]
            priorProcesses[key] = current

            let cachedClassification = processClassifications[key]
            let resolvedClassification: CachedProcessClassification
            if let cachedClassification,
               cachedClassification.name == counter.name,
               cachedClassification.path == counter.path {
                resolvedClassification = cachedClassification
            } else {
                resolvedClassification = Self.classification(for: counter)
                processClassifications[key] = resolvedClassification
            }
            let classification = resolvedClassification.classification
            let bundleIdentifier = resolvedClassification.bundleIdentifier
            livePIDsByGroup[classification.groupID, default: []].insert(counter.pid)
            liveSessionsByGroup[classification.groupID, default: []].insert(ProcessSession(
                pid: counter.pid,
                startAbstime: counter.startAbstime
            ))
            var metadata = groupMetadata[classification.groupID] ?? GroupMetadata(
                name: classification.displayName,
                path: counter.path,
                appBundlePath: classification.appBundlePath,
                bundleIdentifier: bundleIdentifier,
                historyIdentity: historyIdentityProvider.applicationIdentity(
                    bundleIdentifier: bundleIdentifier,
                    fallbackIdentity: bundleIdentifier == nil
                        ? HistoryApplicationIdentity.stableFallback(
                            processName: classification.displayName
                        )
                        : classification.groupID
                ),
                pids: [],
                sessions: [],
                brand: classification.brand,
                brandIsVerified: classification.brandIsVerified,
                lastActivity: date
            )
            groupMetadata[classification.groupID] = metadata

            guard let prior else {
                // A newly observed process has no delta yet. Its activity remains in the
                // system-layer residual until the next sample establishes attribution.
                continue
            }
            let readDeltaValue = Self.validProcessDelta(current.read, prior.read)
            let writeDeltaValue = Self.validProcessDelta(current.written, prior.written)
            let cpuDeltaValue = Self.validProcessDelta(
                current.cpuTimeNanoseconds,
                prior.cpuTimeNanoseconds
            )
            let readDelta = readDeltaValue ?? 0
            let writeDelta = writeDeltaValue ?? 0
            let cpuDelta = cpuDeltaValue ?? 0
            let receivedDeltaValue = Self.validProcessDelta(
                current.networkReceived, prior.networkReceived
            )
            let sentDeltaValue = Self.validProcessDelta(
                current.networkSent, prior.networkSent
            )
            let networkAvailable = receivedDeltaValue != nil && sentDeltaValue != nil
            let receivedDelta = receivedDeltaValue ?? 0
            let sentDelta = sentDeltaValue ?? 0
            let residentMemory = counter.residentMemoryBytes
            var unavailableMetrics: HistoryApplicationMetricSet = []
            if readDeltaValue == nil { unavailableMetrics.insert(.read) }
            if writeDeltaValue == nil { unavailableMetrics.insert(.write) }
            if cpuDeltaValue == nil { unavailableMetrics.insert(.cpu) }
            if Self.networkCounterHasGap(
                rawCurrent: counter.networkBytesReceived,
                current: current.networkReceived,
                previous: prior.networkReceived,
                delta: receivedDeltaValue
            ) {
                unavailableMetrics.insert(.networkReceive)
            }
            if Self.networkCounterHasGap(
                rawCurrent: counter.networkBytesSent,
                current: current.networkSent,
                previous: prior.networkSent,
                delta: sentDeltaValue
            ) {
                unavailableMetrics.insert(.networkSend)
            }
            let hasActivity = readDelta > 0 || writeDelta > 0 || cpuDelta > 0
                || receivedDelta > 0 || sentDelta > 0
                || residentMemory > 0
                || !unavailableMetrics.isEmpty
            guard hasActivity || groupHistory[classification.groupID] != nil else { continue }

            var existing = groupedDeltas[classification.groupID]
                ?? (0, 0, 0, 0, 0, 0, false, [])
            existing.unavailableMetrics.formUnion(unavailableMetrics)
            existing.read = Self.addProcessMetric(
                existing.read, readDelta, metric: .read,
                unavailable: &existing.unavailableMetrics
            )
            existing.written = Self.addProcessMetric(
                existing.written, writeDelta, metric: .write,
                unavailable: &existing.unavailableMetrics
            )
            existing.cpu = Self.addProcessMetric(
                existing.cpu, cpuDelta, metric: .cpu,
                unavailable: &existing.unavailableMetrics
            )
            existing.networkReceived = Self.addProcessMetric(
                existing.networkReceived, receivedDelta, metric: .networkReceive,
                unavailable: &existing.unavailableMetrics
            )
            existing.networkSent = Self.addProcessMetric(
                existing.networkSent, sentDelta, metric: .networkSend,
                unavailable: &existing.unavailableMetrics
            )
            existing.memory = Self.addingClamped(existing.memory, residentMemory)
            existing.networkAvailable = (
                // nettop omits helpers with no network observations. An app-level sample is
                // usable when any grouped member has a valid counter delta; a source-wide
                // failure is still rejected later through processNetworkAvailable.
                existing.networkAvailable || networkAvailable
            )
            groupedDeltas[classification.groupID] = existing
            if hasActivity {
                metadata.lastActivity = date
                groupMetadata[classification.groupID] = metadata
            }
        }

        priorProcesses = priorProcesses.filter { liveKeys.contains($0.key) }
        processClassifications = processClassifications.filter { liveKeys.contains($0.key) }
        for groupID in groupMetadata.keys {
            groupMetadata[groupID]?.pids = livePIDsByGroup[groupID] ?? []
            groupMetadata[groupID]?.sessions = liveSessionsByGroup[groupID] ?? []
        }
        activeApplicationCount = livePIDsByGroup.count

        for (groupID, delta) in groupedDeltas {
            groupHistory[groupID, default: []].append(ProcessRateSample(
                timestamp: date,
                duration: duration,
                bytesRead: delta.read,
                bytesWritten: delta.written,
                cpuTimeNanoseconds: delta.cpu,
                networkBytesReceived: delta.networkReceived,
                networkBytesSent: delta.networkSent,
                memoryBytes: delta.memory,
                networkAvailable: delta.networkAvailable
                    && !delta.unavailableMetrics.contains(.networkReceive)
                    && !delta.unavailableMetrics.contains(.networkSend),
                unavailableMetrics: delta.unavailableMetrics
            ))
        }

        let attributedWriteBytes = groupedDeltas.values.reduce(UInt64(0)) { total, delta in
            guard !delta.unavailableMetrics.contains(.write) else { return total }
            return Self.addingClamped(total, delta.written)
        }
        processWriteTotals.append(ProcessWriteTotalSample(
            timestamp: date,
            duration: duration,
            bytesWritten: attributedWriteBytes,
            hasBaseline: hasBaseline
        ))
        if processWriteTotals.count > 3_600 {
            processWriteTotals.removeFirst(processWriteTotals.count - 3_600)
        }
        isProcessWriteAttributionAvailable = processWriteTotals.contains { $0.hasBaseline }

        let applications: [HistoryApplicationSample] = groupedDeltas.compactMap {
            groupID, delta -> HistoryApplicationSample? in
            guard let metadata = groupMetadata[groupID] else { return nil }
            return HistoryApplicationSample(
                identity: metadata.historyIdentity,
                name: metadata.name,
                readBytes: delta.read,
                writeBytes: delta.written,
                cpuTimeNanoseconds: delta.cpu,
                networkReceiveBytes: delta.networkReceived,
                networkSendBytes: delta.networkSent,
                unavailableMetrics: delta.unavailableMetrics
            )
        }
        let totals = groupedDeltas.values.reduce(
            (cpu: UInt64(0), write: UInt64(0), received: UInt64(0), sent: UInt64(0))
        ) { partial, delta in
            (
                Self.addingClamped(partial.cpu, delta.cpu),
                Self.addingClamped(partial.write, delta.written),
                Self.addingClamped(partial.received, delta.networkReceived),
                Self.addingClamped(partial.sent, delta.networkSent)
            )
        }
        return ProcessIngestResult(
            applications: applications,
            // Per-process counters are a best-effort attribution source. A missing, reset,
            // or protected process is deliberately omitted from the attributed subtotal so
            // its activity remains in the host/device residual. Only a source-wide network
            // failure makes the corresponding residual unavailable.
            cpuTimeNanoseconds: hasBaseline ? totals.cpu : nil,
            bytesWritten: hasBaseline ? totals.write : nil,
            networkBytesReceived: hasBaseline && isProcessNetworkAvailable
                ? totals.received
                : nil,
            networkBytesSent: hasBaseline && isProcessNetworkAvailable
                ? totals.sent
                : nil
        )
    }

    private func ingestSystemLayer(
        at date: Date,
        duration: TimeInterval,
        hasBaseline: Bool,
        diskBytesWritten: UInt64?,
        systemCPUPercent: Double?,
        systemNetworkReceived: UInt64?,
        systemNetworkSent: UInt64?,
        processes: ProcessIngestResult
    ) {
        guard hasBaseline else { return }
        let processCPUPercent = processes.cpuTimeNanoseconds.map {
            Double($0) / max(0.1, duration) / 1_000_000_000 * 100
        }
        let hostCPUPercent = systemCPUPercent.map {
            $0 * Double(logicalProcessorCount)
        }
        systemLayerHistory.append(SystemLayerSample(
            timestamp: date,
            duration: duration,
            cpuPercent: Self.residual(hostCPUPercent, processCPUPercent),
            bytesWritten: Self.residual(diskBytesWritten, processes.bytesWritten),
            networkBytesReceived: Self.residual(
                systemNetworkReceived, processes.networkBytesReceived
            ),
            networkBytesSent: Self.residual(systemNetworkSent, processes.networkBytesSent)
        ))
        if systemLayerHistory.count > 3_600 {
            systemLayerHistory.removeFirst(systemLayerHistory.count - 3_600)
        }
    }

    nonisolated private static func residual(_ total: UInt64?, _ attributed: UInt64?) -> UInt64? {
        guard let total, let attributed else { return nil }
        return total >= attributed ? total - attributed : 0
    }

    nonisolated private static func residual(_ total: Double?, _ attributed: Double?) -> Double? {
        guard let total, let attributed, total.isFinite, attributed.isFinite else { return nil }
        return max(0, total - attributed)
    }

    nonisolated private static func addingClamped(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let result = lhs.addingReportingOverflow(rhs)
        return result.overflow ? .max : result.partialValue
    }

    nonisolated private static func validProcessCounter(_ value: UInt64) -> UInt64? {
        value < UInt64(Int64.max) ? value : nil
    }

    nonisolated private static func validProcessDelta(
        _ current: UInt64?,
        _ previous: UInt64?
    ) -> UInt64? {
        guard let current, let previous, current >= previous else { return nil }
        return current - previous
    }

    nonisolated private static func networkCounterHasGap(
        rawCurrent: UInt64?,
        current: UInt64?,
        previous: UInt64?,
        delta: UInt64?
    ) -> Bool {
        // nettop legitimately omits members without observations and can start
        // publishing a process after its process counters already have a baseline.
        // That first valid value establishes a network baseline; it is not a gap.
        guard rawCurrent != nil else { return false }
        guard current != nil else { return true }
        guard previous != nil else { return false }
        return delta == nil
    }

    nonisolated private static func addProcessMetric(
        _ total: UInt64,
        _ value: UInt64,
        metric: HistoryApplicationMetricSet,
        unavailable: inout HistoryApplicationMetricSet
    ) -> UInt64 {
        guard !unavailable.contains(metric) else { return 0 }
        let result = total.addingReportingOverflow(value)
        guard !result.overflow, result.partialValue < UInt64(Int64.max) else {
            unavailable.insert(metric)
            return 0
        }
        return result.partialValue
    }

    private func scheduleProcessSummaryRebuild(
        at date: Date,
        priority: TaskPriority
    ) {
        let observedDuration = min(
            selectedRange.seconds,
            max(1, date.timeIntervalSince(startedAt ?? date))
        )

        processSummaryTask?.cancel()
        processSummaryGeneration += 1
        let generation = processSummaryGeneration
        let historySnapshot = groupHistory
        let metadataSnapshot = groupMetadata
        let systemLayerSnapshot = systemLayerHistory
        let range = selectedRange
        let processNetworkAvailable = isProcessNetworkAvailable
        let worker = Task<([ProcessActivity], SystemLayerActivity?, ProcessLeaders)?, Never>.detached(
            priority: priority
        ) {
            let processes = Self.buildProcessSummaries(
                history: historySnapshot,
                metadata: metadataSnapshot,
                at: date,
                range: range,
                observedDuration: observedDuration,
                processNetworkAvailable: processNetworkAvailable
            )
            guard let processes else { return nil }
            return (
                processes,
                Self.buildSystemLayerSummary(
                    history: systemLayerSnapshot, at: date, range: range
                ), ProcessLeaders(processes)
            )
        }

        processSummaryTask = Task { [weak self] in
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled,
                  generation == processSummaryGeneration,
                  let result
            else { return }
            processes = result.0
            systemLayerActivity = result.1
            leaders = result.2
            processSummaryDate = date
            processSummaryRange = range
            selectedCoverage = min(1, observedDuration / range.seconds)
            processSummaryRevision &+= 1
            updateHealth(at: date)
        }
    }

    func waitForPendingProcessSummary() async {
        await processSummaryTask?.value
    }

    nonisolated private static func buildProcessSummaries(
        history groupHistory: [String: [ProcessRateSample]],
        metadata groupMetadata: [String: GroupMetadata],
        at date: Date,
        range: SampleRange,
        observedDuration: TimeInterval,
        processNetworkAvailable: Bool
    ) -> [ProcessActivity]? {
        let cutoff = date.addingTimeInterval(-range.seconds)

        var result: [ProcessActivity] = []
        for (groupID, history) in groupHistory {
            guard !Task.isCancelled else { return nil }
            let startIndex = Self.firstSampleIndex(onOrAfter: cutoff, in: history)
            let selected = history[startIndex...]
            guard !selected.isEmpty, let metadata = groupMetadata[groupID] else { continue }

            var totalRead: UInt64 = 0
            var totalWritten: UInt64 = 0
            var totalReceived: UInt64 = 0
            var totalSent: UInt64 = 0
            var networkReceived: UInt64 = 0
            var networkSent: UInt64 = 0
            var networkObservedDuration = 0.0
            var peakWriteRate = 0.0
            var cpuTotal = 0.0
            var peakCPU = 0.0
            var peakMemory: UInt64 = 0
            var sampleCount = 0
            var metricNetworkSegment = 0
            var metricNetworkWasAvailable = false
            var intervalUnavailableMetrics: HistoryApplicationMetricSet = []
            var metrics: [ProcessMetricPoint] = []
            let metricIndices = Self.downsampledProcessSampleIndices(
                history,
                range: startIndex..<history.endIndex,
                maxCount: 240
            )
            let metricIndexSet = Set(metricIndices)

            for index in startIndex..<history.endIndex {
                let sample = history[index]
                let duration = max(0.1, sample.duration)
                let readAvailable = !sample.unavailableMetrics.contains(.read)
                let writeAvailable = !sample.unavailableMetrics.contains(.write)
                let cpuAvailable = !sample.unavailableMetrics.contains(.cpu)
                let writeRate = writeAvailable
                    ? Double(sample.bytesWritten) / duration
                    : nil
                let cpu = cpuAvailable
                    ? Double(sample.cpuTimeNanoseconds) / duration / 1_000_000_000 * 100
                    : nil
                intervalUnavailableMetrics.formUnion(sample.unavailableMetrics)
                if readAvailable { totalRead = Self.addingClamped(totalRead, sample.bytesRead) }
                if writeAvailable {
                    totalWritten = Self.addingClamped(totalWritten, sample.bytesWritten)
                    peakWriteRate = max(peakWriteRate, writeRate ?? 0)
                }
                if let cpu {
                    cpuTotal += cpu
                    peakCPU = max(peakCPU, cpu)
                    sampleCount += 1
                }
                peakMemory = max(peakMemory, sample.memoryBytes)
                if !sample.unavailableMetrics.contains(.networkReceive) {
                    totalReceived = Self.addingClamped(
                        totalReceived, sample.networkBytesReceived
                    )
                }
                if !sample.unavailableMetrics.contains(.networkSend) {
                    totalSent = Self.addingClamped(totalSent, sample.networkBytesSent)
                }
                if sample.networkAvailable {
                    networkReceived += sample.networkBytesReceived
                    networkSent += sample.networkBytesSent
                    networkObservedDuration += sample.duration
                    if !metricNetworkWasAvailable { metricNetworkSegment += 1 }
                }
                metricNetworkWasAvailable = sample.networkAvailable

                if metricIndexSet.contains(index) {
                    metrics.append(ProcessMetricPoint(
                        timestamp: sample.timestamp,
                        readBytesPerSecond: readAvailable
                            ? Double(sample.bytesRead) / duration
                            : nil,
                        writeBytesPerSecond: writeRate,
                        cpuPercent: cpu,
                        networkReceiveBytesPerSecond: sample.networkAvailable
                            ? Double(sample.networkBytesReceived) / duration
                            : nil,
                        networkSendBytesPerSecond: sample.networkAvailable
                            ? Double(sample.networkBytesSent) / duration
                            : nil,
                        networkSegment: metricNetworkSegment,
                        memoryBytes: sample.memoryBytes
                    ))
                }
            }

            let currentRate = GroupRates(
                read: processWindowAverage(history, endingAt: date) {
                    Double($0.bytesRead) / max(0.1, $0.duration)
                } where: { !$0.unavailableMetrics.contains(.read) },
                write: processWindowAverage(history, endingAt: date) {
                    Double($0.bytesWritten) / max(0.1, $0.duration)
                } where: { !$0.unavailableMetrics.contains(.write) },
                cpu: processWindowAverage(history, endingAt: date) {
                    Double($0.cpuTimeNanoseconds)
                        / max(0.1, $0.duration) / 1_000_000_000 * 100
                } where: { !$0.unavailableMetrics.contains(.cpu) },
                networkReceived: processWindowAverage(
                    history,
                    endingAt: date,
                    where: \.networkAvailable
                ) {
                    Double($0.networkBytesReceived) / max(0.1, $0.duration)
                },
                networkSent: processWindowAverage(
                    history,
                    endingAt: date,
                    where: \.networkAvailable
                ) {
                    Double($0.networkBytesSent) / max(0.1, $0.duration)
                },
                memory: history.last?.memoryBytes ?? 0,
                networkAvailable: history.last?.networkAvailable == true
                    && processNetworkAvailable
            )
            result.append(ProcessActivity(
                id: groupID,
                name: metadata.name,
                executablePath: metadata.path,
                appBundlePath: metadata.appBundlePath,
                pids: metadata.pids.sorted(),
                sessions: metadata.sessions.sorted { lhs, rhs in
                    lhs.pid == rhs.pid
                        ? lhs.startAbstime < rhs.startAbstime
                        : lhs.pid < rhs.pid
                },
                memberCount: metadata.pids.count,
                currentReadBytesPerSecond: currentRate.read,
                currentWriteBytesPerSecond: currentRate.write,
                currentCPUPercent: currentRate.cpu,
                currentNetworkReceiveBytesPerSecond: currentRate.networkReceived,
                currentNetworkSendBytesPerSecond: currentRate.networkSent,
                currentMemoryBytes: currentRate.memory,
                totalReadBytes: totalRead,
                totalWriteBytes: totalWritten,
                totalNetworkReceivedBytes: totalReceived,
                totalNetworkSentBytes: totalSent,
                averageWriteBytesPerSecond: Double(totalWritten) / observedDuration,
                peakWriteBytesPerSecond: peakWriteRate,
                averageCPUPercent: sampleCount > 0 ? cpuTotal / Double(sampleCount) : 0,
                peakCPUPercent: peakCPU,
                peakMemoryBytes: peakMemory,
                averageNetworkReceiveBytesPerSecond: networkObservedDuration > 0
                    ? Double(networkReceived) / networkObservedDuration
                    : 0,
                averageNetworkSendBytesPerSecond: networkObservedDuration > 0
                    ? Double(networkSent) / networkObservedDuration
                    : 0,
                isNetworkAvailable: networkObservedDuration > 0 && currentRate.networkAvailable,
                currentUnavailableMetrics: history.last?.unavailableMetrics ?? [],
                intervalUnavailableMetrics: intervalUnavailableMetrics,
                metrics: metrics,
                brand: metadata.brand,
                brandIsVerified: metadata.brandIsVerified,
                lastActivity: metadata.lastActivity
            ))
        }

        return result
            .sorted {
                activityScore($0) > activityScore($1)
            }
            .prefix(200)
            .map { $0 }
    }

    nonisolated private static func buildSystemLayerSummary(
        history: [SystemLayerSample],
        at date: Date,
        range: SampleRange
    ) -> SystemLayerActivity? {
        let cutoff = date.addingTimeInterval(-range.seconds)
        let startIndex = history.firstIndex { $0.timestamp >= cutoff } ?? history.endIndex
        let selected = history[startIndex...]
        guard !selected.isEmpty else { return nil }

        let cpu = completeWindowAverage(
            Array(selected), endingAt: date, value: \.cpuPercent
        )
        let currentWrite = completeWindowAverage(Array(selected), endingAt: date) { sample in
            sample.bytesWritten.map { Double($0) / max(0.1, sample.duration) }
        }
        let writeValues = selected.compactMap(\.bytesWritten)
        let writesComplete = writeValues.count == selected.count
        let totalWrite = writesComplete
            ? writeValues.reduce(UInt64(0), addingClamped)
            : nil
        let peakWrite = writesComplete
            ? selected.compactMap { sample in
                sample.bytesWritten.map { Double($0) / max(0.1, sample.duration) }
            }.max()
            : nil
        let averageReceive = latestCompleteIntervalAverage(Array(selected)) {
            $0.networkBytesReceived
        }
        let averageSend = latestCompleteIntervalAverage(Array(selected)) {
            $0.networkBytesSent
        }

        return SystemLayerActivity(
            currentCPUPercent: cpu,
            totalWriteBytes: totalWrite,
            currentWriteBytesPerSecond: currentWrite,
            peakWriteBytesPerSecond: peakWrite,
            averageNetworkReceiveBytesPerSecond: averageReceive,
            averageNetworkSendBytesPerSecond: averageSend
        )
    }

    nonisolated private static func completeWindowAverage(
        _ samples: [SystemLayerSample],
        endingAt end: Date,
        value: (SystemLayerSample) -> Double?
    ) -> Double? {
        let windowStart = end.addingTimeInterval(-5)
        var weightedTotal = 0.0
        var observedDuration = 0.0
        for sample in samples.reversed() {
            let sampleEnd = min(sample.timestamp, end)
            let sampleStart = sample.timestamp.addingTimeInterval(-max(0, sample.duration))
            if sampleEnd <= windowStart { break }
            let overlap = sampleEnd.timeIntervalSince(max(sampleStart, windowStart))
            guard overlap > 0 else { continue }
            guard let metric = value(sample) else { return nil }
            weightedTotal += metric * overlap
            observedDuration += overlap
        }
        return observedDuration > 0 ? weightedTotal / observedDuration : nil
    }

    nonisolated private static func latestCompleteIntervalAverage(
        _ samples: [SystemLayerSample],
        bytes: (SystemLayerSample) -> UInt64?
    ) -> Double? {
        var total = UInt64(0)
        var duration = 0.0
        for sample in samples.reversed() {
            guard let value = bytes(sample) else {
                // Missing leading samples are normal while the asynchronous process-network
                // source establishes its first baseline. A missing latest sample is still a
                // real current gap; after recovery, report only the new contiguous segment.
                break
            }
            total = addingClamped(total, value)
            duration += sample.duration
        }
        return duration > 0 ? Double(total) / duration : nil
    }

    private func trimHistoryIfNeeded(at date: Date) {
        guard lastHistoryTrimAt.map({ date.timeIntervalSince($0) >= 60 }) ?? true else {
            return
        }
        lastHistoryTrimAt = date
        let cutoff = date.addingTimeInterval(-3_600)
        processWriteTotals.removeAll { $0.timestamp < cutoff }
        systemLayerHistory.removeAll { $0.timestamp < cutoff }
        for groupID in groupHistory.keys {
            guard var history = groupHistory[groupID] else { continue }
            let firstValid = Self.firstSampleIndex(onOrAfter: cutoff, in: history)
            if firstValid == history.endIndex {
                groupHistory.removeValue(forKey: groupID)
                groupMetadata.removeValue(forKey: groupID)
            } else if firstValid > history.startIndex {
                history.removeFirst(firstValid)
                groupHistory[groupID] = history
            }
        }
    }

    private func diskWindowAverage(
        _ samples: [DiskWindowSample],
        endingAt end: Date,
        value: (DiskWindowSample) -> Double
    ) -> Double {
        timeWeightedAverage(
            samples.map {
                TimedRate(timestamp: $0.timestamp, duration: $0.duration, value: value($0))
            },
            endingAt: end
        )
    }

    private func recentProcessWriteAverage() -> Double {
        guard let end = processWriteTotals.last?.timestamp else { return 0 }
        return timeWeightedAverage(
            recentWindow(processWriteTotals, endingAt: end, ordered: orderedSamples, timestamp: \.timestamp).compactMap { sample in
                guard sample.hasBaseline else { return nil }
                return TimedRate(
                    timestamp: sample.timestamp,
                    duration: sample.duration,
                    value: Double(sample.bytesWritten) / max(0.1, sample.duration)
                )
            },
            endingAt: end
        )
    }

    nonisolated private static func processWindowAverage(
        _ samples: [ProcessRateSample],
        endingAt end: Date,
        where include: KeyPath<ProcessRateSample, Bool>? = nil,
        value: (ProcessRateSample) -> Double
    ) -> Double {
        let windowStart = end.addingTimeInterval(-5)
        var weightedTotal = 0.0
        var observedDuration = 0.0
        for sample in samples.reversed() {
            let sampleEnd = min(sample.timestamp, end)
            let sampleStart = sample.timestamp.addingTimeInterval(-max(0, sample.duration))
            if sampleEnd <= windowStart { break }
            guard include.map({ sample[keyPath: $0] }) ?? true else { continue }
            let overlap = sampleEnd.timeIntervalSince(max(sampleStart, windowStart))
            guard overlap > 0 else { continue }
            weightedTotal += value(sample) * overlap
            observedDuration += overlap
        }
        return observedDuration > 0 ? weightedTotal / observedDuration : 0
    }

    nonisolated private static func processWindowAverage(
        _ samples: [ProcessRateSample],
        endingAt end: Date,
        value: (ProcessRateSample) -> Double,
        where include: (ProcessRateSample) -> Bool
    ) -> Double {
        let windowStart = end.addingTimeInterval(-5)
        var weightedTotal = 0.0
        var observedDuration = 0.0
        for sample in samples.reversed() {
            let sampleEnd = min(sample.timestamp, end)
            let sampleStart = sample.timestamp.addingTimeInterval(-max(0, sample.duration))
            if sampleEnd <= windowStart { break }
            guard include(sample) else { continue }
            let overlap = sampleEnd.timeIntervalSince(max(sampleStart, windowStart))
            guard overlap > 0 else { continue }
            weightedTotal += value(sample) * overlap
            observedDuration += overlap
        }
        return observedDuration > 0 ? weightedTotal / observedDuration : 0
    }

    private func updateHealth(at date: Date) {
        guard isCollecting else {
            health = .stopped
            return
        }

        let elevated = (isDiskAvailable && currentWriteRate >= Self.elevatedDeviceWriteRate)
            || processes.contains {
                !$0.currentUnavailableMetrics.contains(.write)
                    && $0.currentWriteBytesPerSecond >= Self.elevatedProcessWriteRate
            }
        if elevated {
            elevatedSince = elevatedSince ?? date
            health = .elevated(duration: date.timeIntervalSince(elevatedSince ?? date))
        } else {
            elevatedSince = nil
            health = points.count < 2 ? .starting : .normal
        }
    }

    nonisolated private static func firstSampleIndex(
        onOrAfter cutoff: Date,
        in samples: [ProcessRateSample]
    ) -> Int {
        var lower = samples.startIndex
        var upper = samples.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if samples[middle].timestamp < cutoff {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    nonisolated private static func downsampledProcessSampleIndices(
        _ samples: [ProcessRateSample],
        range: Range<Int>,
        maxCount: Int
    ) -> [Int] {
        guard range.count > maxCount, maxCount >= 12 else {
            return Array(range)
        }

        let dimensions = 5
        let bucketCount = max(1, (maxCount - 2) / (dimensions * 2))
        let interiorStart = range.lowerBound + 1
        let interiorEnd = range.upperBound - 1
        let interiorCount = max(0, interiorEnd - interiorStart)
        let bucketSize = max(1, Int(ceil(Double(interiorCount) / Double(bucketCount))))
        var selected: Set<Int> = [range.lowerBound, range.upperBound - 1]

        var previousNetworkAvailability = samples[range.lowerBound].networkAvailable
        for index in (range.lowerBound + 1)..<range.upperBound {
            let available = samples[index].networkAvailable
            if available != previousNetworkAvailability {
                selected.insert(index - 1)
                selected.insert(index)
            }
            previousNetworkAvailability = available
        }

        var bucketStart = interiorStart
        while bucketStart < interiorEnd {
            let bucketEnd = min(interiorEnd, bucketStart + bucketSize)
            var minima = Array(repeating: (value: Double.infinity, index: bucketStart), count: dimensions)
            var maxima = Array(repeating: (value: -Double.infinity, index: bucketStart), count: dimensions)

            for index in bucketStart..<bucketEnd {
                let sample = samples[index]
                let duration = max(0.1, sample.duration)
                let values: [Double?] = [
                    sample.unavailableMetrics.contains(.read)
                        ? nil : Double(sample.bytesRead) / duration,
                    sample.unavailableMetrics.contains(.write)
                        ? nil : Double(sample.bytesWritten) / duration,
                    sample.unavailableMetrics.contains(.cpu)
                        ? nil : Double(sample.cpuTimeNanoseconds) / duration / 1_000_000_000 * 100,
                    sample.networkAvailable ? Double(sample.networkBytesReceived) / duration : nil,
                    sample.networkAvailable ? Double(sample.networkBytesSent) / duration : nil
                ]
                for dimension in values.indices {
                    guard let value = values[dimension] else { continue }
                    if value < minima[dimension].value { minima[dimension] = (value, index) }
                    if value > maxima[dimension].value { maxima[dimension] = (value, index) }
                }
            }

            for dimension in 0..<dimensions where minima[dimension].value.isFinite {
                selected.insert(minima[dimension].index)
                selected.insert(maxima[dimension].index)
            }
            bucketStart = bucketEnd
        }
        return selected.sorted()
    }
}

private func safeDelta(_ current: UInt64, _ previous: UInt64) -> UInt64 {
    current >= previous ? current - previous : 0
}

func optionalCounterDelta(_ current: UInt64?, _ previous: UInt64?) -> UInt64? {
    guard let current, let previous else { return nil }
    return safeDelta(current, previous)
}

private func activityScore(_ process: ProcessActivity) -> Double {
    let disk = process.currentUnavailableMetrics.contains(.write)
        ? 0 : process.currentWriteBytesPerSecond / 5_000_000
    let cpu = process.currentUnavailableMetrics.contains(.cpu)
        ? 0 : process.currentCPUPercent / 25
    let network = process.isNetworkAvailable
        ? (process.currentNetworkReceiveBytesPerSecond
            + process.currentNetworkSendBytesPerSecond) / 5_000_000
        : 0
    return max(disk, cpu, network)
}

struct TimedRate: Sendable {
    let timestamp: Date
    let duration: TimeInterval
    let value: Double
}

func timeWeightedAverage(
    _ samples: [TimedRate],
    endingAt end: Date,
    window: TimeInterval = 5
) -> Double {
    let windowStart = end.addingTimeInterval(-window)
    var weightedTotal = 0.0
    var observedDuration = 0.0

    for sample in samples {
        let sampleEnd = min(sample.timestamp, end)
        let sampleStart = sample.timestamp.addingTimeInterval(-max(0, sample.duration))
        let overlapStart = max(sampleStart, windowStart)
        let overlap = sampleEnd.timeIntervalSince(overlapStart)
        guard overlap > 0 else { continue }
        weightedTotal += sample.value * overlap
        observedDuration += overlap
    }
    return observedDuration > 0 ? weightedTotal / observedDuration : 0
}

/// A sample is timestamped at the end of its interval. Preserve the full interval
/// for the first overlap and let timeWeightedAverage clip its duration.
func recentWindow<Point>(_ points: [Point], endingAt end: Date, ordered: Bool,
                         timestamp: KeyPath<Point, Date>) -> ArraySlice<Point> {
    guard ordered else { return points[...] }
    let cutoff = end.addingTimeInterval(-5)
    var start = points.endIndex
    while start > points.startIndex, points[start - 1][keyPath: timestamp] > cutoff { start -= 1 }
    return points[start...]
}
