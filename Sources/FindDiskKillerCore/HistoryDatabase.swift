import Foundation
import os
import SQLite3

public enum HistoryDatabaseLocation: Sendable {
    case memory
    case file(URL)
}

protocol HistoryFileOperating: Sendable {
    func createDirectory(at url: URL) throws
    func setPermissions(_ permissions: Int, at url: URL) throws
    func excludeFromBackup(_ url: URL) throws
    func fileExists(at url: URL) -> Bool
    func removeItem(at url: URL) throws
    func fileSize(at url: URL) -> Int64
}

struct LiveHistoryFileOperations: HistoryFileOperating {
    func createDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    func setPermissions(_ permissions: Int, at url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: url.path
        )
    }

    func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    func fileExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func removeItem(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    func fileSize(at url: URL) -> Int64 {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size]
            as? NSNumber
        else { return 0 }
        return size.int64Value
    }
}

public struct HistoryDatabaseError: Error, LocalizedError, Sendable {
    public let message: String
    public let isRetryable: Bool

    public init(message: String, isRetryable: Bool = false) {
        self.message = message
        self.isRetryable = isRetryable
    }

    public var errorDescription: String? { message }
}

private final class SQLiteConnection: @unchecked Sendable {
    private var storedHandle: OpaquePointer?
    var handle: OpaquePointer {
        precondition(storedHandle != nil, "SQLite connection is closed")
        return storedHandle!
    }

    init(path: String) throws {
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(
            path,
            &pointer,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw HistoryDatabaseError(message: "Unable to open monitoring history")
        }
        storedHandle = pointer
    }

    func close() throws {
        guard let storedHandle else { return }
        guard sqlite3_close_v2(storedHandle) == SQLITE_OK else {
            throw HistoryDatabaseError(message: "Unable to close monitoring history")
        }
        self.storedHandle = nil
    }

    deinit {
        if let storedHandle { sqlite3_close_v2(storedHandle) }
    }
}

struct HistoryMinuteBucket: Sendable {
    let startEpoch: Int64
    var observedSeconds = 0.0
    var diskObservedSeconds = 0.0
    var diskReadBytes: UInt64 = 0
    var diskWriteBytes: UInt64 = 0
    var cpuSeconds = 0.0
    var cpuObservedSeconds = 0.0
    var cpuPeak: Double?
    var networkObservedSeconds = 0.0
    var networkReceiveBytes: UInt64 = 0
    var networkSendBytes: UInt64 = 0
    var applications: [String: MutableApplicationBucket] = [:]
    var devices: [String: MutableDeviceBucket] = [:]
    var capacity: [CapacityObservation] = []

    mutating func add(_ sample: HistorySample) {
        let duration = max(0, min(sample.duration, 60))
        observedSeconds += duration
        if sample.diskStatsAvailable {
            diskObservedSeconds += duration
            diskReadBytes = diskReadBytes.addingClamped(sample.diskReadBytes)
            diskWriteBytes = diskWriteBytes.addingClamped(sample.diskWriteBytes)
        }
        if sample.networkStatsAvailable {
            networkObservedSeconds += duration
            networkReceiveBytes = networkReceiveBytes.addingClamped(sample.networkReceiveBytes)
            networkSendBytes = networkSendBytes.addingClamped(sample.networkSendBytes)
        }
        if let cpu = sample.cpuPercent, cpu.isFinite {
            let bounded = max(0, cpu)
            cpuSeconds += bounded / 100 * duration
            cpuObservedSeconds += duration
            cpuPeak = max(cpuPeak ?? bounded, bounded)
        }
        for app in sample.applications {
            var bucket = applications[app.identity] ?? MutableApplicationBucket(name: app.name)
            bucket.add(app)
            applications[app.identity] = bucket
        }
        for device in sample.devices {
            var bucket = devices[device.identity] ?? MutableDeviceBucket(name: device.name)
            bucket.readBytes = bucket.readBytes.addingClamped(device.readBytes)
            bucket.writeBytes = bucket.writeBytes.addingClamped(device.writeBytes)
            devices[device.identity] = bucket
        }
    }
}

struct MutableApplicationBucket: Sendable {
    var name: String
    var readBytes: UInt64 = 0
    var writeBytes: UInt64 = 0
    var cpuTimeNanoseconds: UInt64 = 0
    var networkReceiveBytes: UInt64 = 0
    var networkSendBytes: UInt64 = 0
    var unavailableMetrics: HistoryApplicationMetricSet = []

    var activityScore: UInt64 {
        readBytes.addingClamped(writeBytes)
            .addingClamped(networkReceiveBytes)
            .addingClamped(networkSendBytes)
    }

    mutating func add(_ sample: HistoryApplicationSample) {
        name = sample.name
        unavailableMetrics.formUnion(sample.unavailableMetrics)
        (readBytes, unavailableMetrics) = Self.addingMetric(
            readBytes, sample.readBytes, metric: .read, unavailable: unavailableMetrics
        )
        (writeBytes, unavailableMetrics) = Self.addingMetric(
            writeBytes, sample.writeBytes, metric: .write, unavailable: unavailableMetrics
        )
        (cpuTimeNanoseconds, unavailableMetrics) = Self.addingMetric(
            cpuTimeNanoseconds, sample.cpuTimeNanoseconds, metric: .cpu,
            unavailable: unavailableMetrics
        )
        (networkReceiveBytes, unavailableMetrics) = Self.addingMetric(
            networkReceiveBytes, sample.networkReceiveBytes, metric: .networkReceive,
            unavailable: unavailableMetrics
        )
        (networkSendBytes, unavailableMetrics) = Self.addingMetric(
            networkSendBytes, sample.networkSendBytes, metric: .networkSend,
            unavailable: unavailableMetrics
        )
    }

    mutating func merge(_ other: Self) {
        unavailableMetrics.formUnion(other.unavailableMetrics)
        (readBytes, unavailableMetrics) = Self.addingMetric(
            readBytes, other.readBytes, metric: .read, unavailable: unavailableMetrics
        )
        (writeBytes, unavailableMetrics) = Self.addingMetric(
            writeBytes, other.writeBytes, metric: .write, unavailable: unavailableMetrics
        )
        (cpuTimeNanoseconds, unavailableMetrics) = Self.addingMetric(
            cpuTimeNanoseconds, other.cpuTimeNanoseconds, metric: .cpu,
            unavailable: unavailableMetrics
        )
        (networkReceiveBytes, unavailableMetrics) = Self.addingMetric(
            networkReceiveBytes, other.networkReceiveBytes, metric: .networkReceive,
            unavailable: unavailableMetrics
        )
        (networkSendBytes, unavailableMetrics) = Self.addingMetric(
            networkSendBytes, other.networkSendBytes, metric: .networkSend,
            unavailable: unavailableMetrics
        )
    }

    private static func addingMetric(
        _ total: UInt64,
        _ value: UInt64,
        metric: HistoryApplicationMetricSet,
        unavailable: HistoryApplicationMetricSet
    ) -> (UInt64, HistoryApplicationMetricSet) {
        var unavailable = unavailable
        guard !unavailable.contains(metric), value < UInt64(Int64.max) else {
            unavailable.insert(metric)
            return (0, unavailable)
        }
        let result = total.addingReportingOverflow(value)
        guard !result.overflow, result.partialValue < UInt64(Int64.max) else {
            unavailable.insert(metric)
            return (0, unavailable)
        }
        return (result.partialValue, unavailable)
    }
}

struct MutableDeviceBucket: Sendable {
    var name: String
    var readBytes: UInt64 = 0
    var writeBytes: UInt64 = 0
}

private extension UInt64 {
    func addingClamped(_ other: UInt64) -> UInt64 {
        let result = addingReportingOverflow(other)
        return result.overflow ? .max : result.partialValue
    }
}

public actor HistoryRecorder {
    private static let maximumPendingBucketCount = 2
    private let database: HistoryDatabase
    private var configuration: HistoryConfiguration
    private var pendingBuckets: [HistoryMinuteBucket] = []
    private var bucket: HistoryMinuteBucket?
    private var timeline = CapacityTimeline()
    private var isClearing = false
    // Capture this at enqueue time, including samples waiting behind a slow
    // topology lookup. Clearing history must also discard that queued work.
    private nonisolated let revision = OSAllocatedUnfairLock(initialState: 0)
    nonisolated var generation: Int { revision.withLock { $0 } }

    public init(
        database: HistoryDatabase,
        configuration: HistoryConfiguration = .init(isEnabled: true)
    ) {
        self.database = database
        self.configuration = configuration
    }

    public func updateConfiguration(_ configuration: HistoryConfiguration) async {
        let wasEnabled = self.configuration.isEnabled
        self.configuration = configuration
        if wasEnabled != configuration.isEnabled {
            revision.withLock { $0 &+= 1 }
            timeline = CapacityTimeline()
        }
        if wasEnabled && !configuration.isEnabled { await flush() }
    }

    // MonitorStore serializes these calls off the sampling loop. A slow or failed
    // topology lookup must never block live monitoring or invent a zero reading.
    func recordMonitoring(_ sample: HistorySample, uptime: TimeInterval, volumes: [VolumeInfo],
                          disks: [RawDiskCounter], generation token: Int) async {
        guard !isClearing, configuration.isEnabled, generation == token else { return }
        var observations: [CapacityObservation] = []
        if timeline.isDue(at: sample.timestamp, uptime: uptime, volumes: volumes, disks: disks) {
            let readings = await CapacitySampler.collect(volumes: volumes, disks: disks)
            guard generation == token, configuration.isEnabled else { return }
            observations = timeline.observe(readings, at: sample.timestamp)
        }
        await record(sample, capacity: observations)
    }

    public func record(_ sample: HistorySample) async {
        await record(sample, capacity: [])
    }

    func record(_ sample: HistorySample, capacity: [CapacityObservation]) async {
        guard !isClearing, configuration.isEnabled else { return }
        let minute = Int64(floor(sample.timestamp.timeIntervalSince1970 / 60) * 60)
        if let existing = bucket, existing.startEpoch != minute {
            let token = generation
            bucket = nil
            let pendingDrained = await drainPendingBuckets()
            guard token == generation else { return }
            let committed = pendingDrained ? await commit(existing) : false
            guard token == generation else { return }
            if !committed { enqueuePending(existing) }
        }
        if bucket == nil { bucket = HistoryMinuteBucket(startEpoch: minute) }
        bucket?.add(sample)
        if !capacity.isEmpty { bucket?.capacity.append(contentsOf: capacity) }
    }

    public func flush() async {
        let token = generation
        guard await drainPendingBuckets(), token == generation else { return }
        guard let bucket else { return }
        self.bucket = nil
        if !(await commit(bucket)), token == generation { enqueuePending(bucket) }
    }

    func stopMonitoring() async {
        timeline = CapacityTimeline()
        await flush()
    }

    public func clear() async throws {
        guard !isClearing else { return }
        isClearing = true
        revision.withLock { $0 &+= 1 }
        defer {
            revision.withLock { $0 &+= 1 }
            isClearing = false
        }
        timeline = CapacityTimeline()
        pendingBuckets.removeAll()
        bucket = nil
        try await database.clear()
    }

    var pendingBucketCountForTesting: Int { pendingBuckets.count }

    private func drainPendingBuckets() async -> Bool {
        let token = generation
        while let pending = pendingBuckets.first {
            guard await commit(pending), token == generation,
                  pendingBuckets.first?.startEpoch == pending.startEpoch else { return false }
            pendingBuckets.removeFirst()
        }
        return true
    }

    private func enqueuePending(_ bucket: HistoryMinuteBucket) {
        pendingBuckets.append(bucket)
        if pendingBuckets.count > Self.maximumPendingBucketCount {
            pendingBuckets.removeFirst(pendingBuckets.count - Self.maximumPendingBucketCount)
        }
    }

    private func commit(_ bucket: HistoryMinuteBucket) async -> Bool {
        do {
            try await database.write(bucket, configuration: configuration)
            return true
        } catch let error as HistoryDatabaseError where error.isRetryable {
            return false
        } catch {
            // The realtime monitor is fail-open. UI status comes from database.storageInfo().
            return true
        }
    }
}

public actor HistoryDatabase {
    private static let currentSchemaVersion: Int32 = 4
    private var connection: SQLiteConnection?
    private let fileURL: URL?
    private let fileOperations: any HistoryFileOperating
    private let identityProvider: any HistoryIdentityProviding
    public private(set) var commitCount = 0
    private var lastSavedAt: Date?
    private var lastError: String?
    private var lastMaintenanceError: String?
    private var isPausedForBudget = false
    private var lastCompactedStart: Date?
    private var lastConfiguration = HistoryConfiguration()
    private var dailyIdentityCache: [Int64: Set<String>] = [:]
    private var checkpointOverrideForTesting: (@Sendable () throws -> Void)?

    public init(location: HistoryDatabaseLocation) throws {
        let operations = LiveHistoryFileOperations()
        let identityProvider = HistoryIdentityProvider.shared
        try identityProvider.validate()
        let setup = try Self.openDatabase(
            location: location,
            fileOperations: operations,
            identityProvider: identityProvider
        )
        connection = setup.connection
        fileURL = setup.fileURL
        fileOperations = operations
        self.identityProvider = identityProvider
    }

    init(
        location: HistoryDatabaseLocation,
        fileOperations: any HistoryFileOperating,
        identityProvider: any HistoryIdentityProviding
    ) throws {
        try identityProvider.validate()
        let setup = try Self.openDatabase(
            location: location,
            fileOperations: fileOperations,
            identityProvider: identityProvider
        )
        connection = setup.connection
        fileURL = setup.fileURL
        self.fileOperations = fileOperations
        self.identityProvider = identityProvider
    }

    private static func openDatabase(
        location: HistoryDatabaseLocation,
        fileOperations: any HistoryFileOperating,
        identityProvider: any HistoryIdentityProviding
    ) throws -> (connection: SQLiteConnection, fileURL: URL?) {
        let path: String
        let fileURL: URL?
        switch location {
        case .memory:
            path = ":memory:"
            fileURL = nil
        case .file(let url):
            let directory = url.deletingLastPathComponent()
            try fileOperations.createDirectory(at: directory)
            try fileOperations.setPermissions(0o700, at: directory)
            try fileOperations.excludeFromBackup(directory)
            path = url.path
            fileURL = url
        }

        let connection = try SQLiteConnection(path: path)
        do {
            try configure(connection.handle)
            try migrate(connection.handle, identityProvider: identityProvider)
            try protectHistoryFiles(at: fileURL, fileOperations: fileOperations)
            return (connection, fileURL)
        } catch {
            try? connection.close()
            throw error
        }
    }

    private static func configure(_ handle: OpaquePointer) throws {
        try execute(on: handle, sql: connectionPragmas)
    }

    private static func migrate(
        _ handle: OpaquePointer,
        identityProvider: any HistoryIdentityProviding
    ) throws {
        let version = try pragmaInt(on: handle, name: "user_version")
        guard version <= currentSchemaVersion else {
            throw HistoryDatabaseError(message: "Monitoring history was created by a newer app version")
        }
        guard version < currentSchemaVersion else {
            try execute(on: handle, sql: currentSchema)
            return
        }

        try execute(on: handle, sql: "BEGIN IMMEDIATE")
        do {
            if try tableExists("system_bucket", on: handle) {
                if try !columnExists("disk_observed_seconds", in: "system_bucket", on: handle) {
                    try execute(
                        on: handle,
                        sql: "ALTER TABLE system_bucket ADD COLUMN disk_observed_seconds REAL NOT NULL DEFAULT 0"
                    )
                    try execute(
                        on: handle,
                        sql: "UPDATE system_bucket SET disk_observed_seconds = observed_seconds"
                    )
                }
                if try !columnExists("network_observed_seconds", in: "system_bucket", on: handle) {
                    try execute(
                        on: handle,
                        sql: "ALTER TABLE system_bucket ADD COLUMN network_observed_seconds REAL NOT NULL DEFAULT 0"
                    )
                    try execute(
                        on: handle,
                        sql: "UPDATE system_bucket SET network_observed_seconds = observed_seconds"
                    )
                }
            }
            try execute(on: handle, sql: currentSchema)
            if try tableExists("app_bucket", on: handle),
               try !columnExists("unavailable_metrics", in: "app_bucket", on: handle) {
                try execute(
                    on: handle,
                    sql: "ALTER TABLE app_bucket ADD COLUMN unavailable_metrics INTEGER NOT NULL DEFAULT 0"
                )
            }
            if try tableExists("app_daily", on: handle),
               try !columnExists("unavailable_metrics", in: "app_daily", on: handle) {
                try execute(
                    on: handle,
                    sql: "ALTER TABLE app_daily ADD COLUMN unavailable_metrics INTEGER NOT NULL DEFAULT 0"
                )
            }
            if version < 3 {
                try repairSaturatedApplicationMetrics(on: handle)
                try consolidateLegacyDailyApplicationIdentities(
                    on: handle,
                    identityProvider: identityProvider
                )
            }
            try execute(on: handle, sql: "PRAGMA user_version = \(currentSchemaVersion)")
            try execute(on: handle, sql: "COMMIT")
        } catch {
            try? execute(on: handle, sql: "ROLLBACK")
            throw error
        }
    }

    private struct MigratedDailyApplicationKey: Hashable {
        let dayEpoch: Int64
        let identity: String
    }

    private static func consolidateLegacyDailyApplicationIdentities(
        on handle: OpaquePointer,
        identityProvider: any HistoryIdentityProviding
    ) throws {
        guard try tableExists("app_daily", on: handle),
              try columnExists("unavailable_metrics", in: "app_daily", on: handle)
        else { return }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            handle,
            """
            SELECT day_epoch, name, read_bytes, write_bytes, cpu_time_ns,
                   network_receive_bytes, network_send_bytes, unavailable_metrics
            FROM app_daily WHERE app_id LIKE 'hmac:%'
            ORDER BY day_epoch, name
            """,
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw HistoryDatabaseError(message: "Unable to migrate application identities")
        }

        var grouped: [MigratedDailyApplicationKey: MutableApplicationBucket] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let dayEpoch = sqlite3_column_int64(statement, 0)
            let name = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            let identity = identityProvider.applicationIdentity(
                bundleIdentifier: nil,
                fallbackIdentity: HistoryApplicationIdentity.stableFallback(processName: name)
            )
            let key = MigratedDailyApplicationKey(dayEpoch: dayEpoch, identity: identity)
            let row = MutableApplicationBucket(
                name: name,
                readBytes: UInt64(max(0, sqlite3_column_int64(statement, 2))),
                writeBytes: UInt64(max(0, sqlite3_column_int64(statement, 3))),
                cpuTimeNanoseconds: UInt64(max(0, sqlite3_column_int64(statement, 4))),
                networkReceiveBytes: UInt64(max(0, sqlite3_column_int64(statement, 5))),
                networkSendBytes: UInt64(max(0, sqlite3_column_int64(statement, 6))),
                unavailableMetrics: HistoryApplicationMetricSet(
                    rawValue: sqlite3_column_int64(statement, 7)
                )
            )
            if var existing = grouped[key] {
                existing.merge(row)
                grouped[key] = existing
            } else {
                grouped[key] = row
            }
        }
        sqlite3_finalize(statement)

        try execute(on: handle, sql: "DELETE FROM app_daily WHERE app_id LIKE 'hmac:%'")
        guard !grouped.isEmpty else { return }

        let sql = """
        INSERT INTO app_daily
        (day_epoch, app_id, name, read_bytes, write_bytes, cpu_time_ns,
         network_receive_bytes, network_send_bytes, unavailable_metrics)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(day_epoch, app_id) DO UPDATE SET
          read_bytes = read_bytes + excluded.read_bytes,
          write_bytes = write_bytes + excluded.write_bytes,
          cpu_time_ns = cpu_time_ns + excluded.cpu_time_ns,
          network_receive_bytes = network_receive_bytes + excluded.network_receive_bytes,
          network_send_bytes = network_send_bytes + excluded.network_send_bytes,
          unavailable_metrics = unavailable_metrics | excluded.unavailable_metrics
        """
        var insertPointer: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &insertPointer, nil) == SQLITE_OK,
              let insert = insertPointer else {
            throw HistoryDatabaseError(message: "Unable to prepare application identity migration")
        }
        defer { sqlite3_finalize(insert) }
        for (key, app) in grouped {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            sqlite3_bind_int64(insert, 1, key.dayEpoch)
            bindText(key.identity, to: insert, at: 2)
            bindText(app.name, to: insert, at: 3)
            try bindMetric(app.readBytes, to: insert, at: 4)
            try bindMetric(app.writeBytes, to: insert, at: 5)
            try bindMetric(app.cpuTimeNanoseconds, to: insert, at: 6)
            try bindMetric(app.networkReceiveBytes, to: insert, at: 7)
            try bindMetric(app.networkSendBytes, to: insert, at: 8)
            sqlite3_bind_int64(insert, 9, app.unavailableMetrics.rawValue)
            guard sqlite3_step(insert) == SQLITE_DONE else {
                throw HistoryDatabaseError(message: "Unable to migrate application identities")
            }
        }
    }

    private static func bindText(_ value: String, to statement: OpaquePointer, at index: Int32) {
        sqlite3_bind_text(
            statement,
            index,
            value,
            -1,
            unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        )
    }

    private static func bindMetric(
        _ value: UInt64,
        to statement: OpaquePointer,
        at index: Int32
    ) throws {
        guard value < UInt64(Int64.max) else {
            throw HistoryDatabaseError(message: "Migrated application metric exceeded its supported range")
        }
        sqlite3_bind_int64(statement, index, Int64(value))
    }

    private static func repairSaturatedApplicationMetrics(on handle: OpaquePointer) throws {
        for table in ["app_bucket", "app_daily"] {
            try execute(
                on: handle,
                sql: """
                UPDATE \(table) SET
                  unavailable_metrics = unavailable_metrics
                    | CASE WHEN read_bytes = 9223372036854775807 THEN 1 ELSE 0 END
                    | CASE WHEN write_bytes = 9223372036854775807 THEN 2 ELSE 0 END
                    | CASE WHEN cpu_time_ns = 9223372036854775807 THEN 4 ELSE 0 END
                    | CASE WHEN network_receive_bytes = 9223372036854775807 THEN 8 ELSE 0 END
                    | CASE WHEN network_send_bytes = 9223372036854775807 THEN 16 ELSE 0 END,
                  read_bytes = CASE WHEN read_bytes = 9223372036854775807 THEN 0 ELSE read_bytes END,
                  write_bytes = CASE WHEN write_bytes = 9223372036854775807 THEN 0 ELSE write_bytes END,
                  cpu_time_ns = CASE WHEN cpu_time_ns = 9223372036854775807 THEN 0 ELSE cpu_time_ns END,
                  network_receive_bytes = CASE
                    WHEN network_receive_bytes = 9223372036854775807 THEN 0
                    ELSE network_receive_bytes END,
                  network_send_bytes = CASE
                    WHEN network_send_bytes = 9223372036854775807 THEN 0
                    ELSE network_send_bytes END
                WHERE read_bytes = 9223372036854775807
                   OR write_bytes = 9223372036854775807
                   OR cpu_time_ns = 9223372036854775807
                   OR network_receive_bytes = 9223372036854775807
                   OR network_send_bytes = 9223372036854775807
                """
            )
        }
    }

    func write(
        _ bucket: HistoryMinuteBucket,
        configuration: HistoryConfiguration
    ) throws {
        lastConfiguration = configuration
        if try isMinuteCommitted(bucket.startEpoch) {
            lastSavedAt = Date(timeIntervalSince1970: TimeInterval(bucket.startEpoch + 60))
            lastError = nil
            isPausedForBudget = false
            return
        }
        let currentSize = totalFileSize()
        let pressure = Self.storagePressureDecision(
            currentSize: currentSize,
            budget: configuration.budgetBytes
        )
        guard pressure.canWrite else {
            isPausedForBudget = true
            throw HistoryDatabaseError(message: "Monitoring history reached its storage budget")
        }
        let shouldCompact = pressure.shouldCompact
        do {
            try execute("BEGIN IMMEDIATE")
            if shouldCompact {
                try compactApplicationDetail(
                    nowEpoch: bucket.startEpoch + 60,
                    retention: configuration.retention
                )
            }
            try insertSystem(bucket, resolution: 60)
            if configuration.savesApplicationActivity {
                try insertApplications(bucket)
                try upsertDailyApplications(bucket)
            }
            try insertDevices(bucket)
            try insertCapacity(bucket.capacity)
            try buildRollups(endingAfter: bucket.startEpoch)
            try applyRetention(nowEpoch: bucket.startEpoch + 60, retention: configuration.retention)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            lastError = String(describing: error)
            throw error
        }

        commitCount += 1
        lastSavedAt = Date(timeIntervalSince1970: TimeInterval(bucket.startEpoch + 60))
        lastError = nil
        isPausedForBudget = false
        if shouldCompact {
            lastCompactedStart = Date(timeIntervalSince1970: TimeInterval(bucket.startEpoch - 6 * 3_600))
        }
        do {
            if let checkpointOverrideForTesting {
                try checkpointOverrideForTesting()
            } else {
                try checkpointIfNeeded(configuration: configuration, force: shouldCompact)
            }
            lastMaintenanceError = nil
        } catch {
            // The minute is already durable. A checkpoint failure must not cause a replay.
            lastMaintenanceError = String(describing: error)
        }
        do {
            try Self.protectHistoryFiles(at: fileURL, fileOperations: fileOperations)
        } catch {
            lastError = String(describing: error)
            throw error
        }
    }

    public func report(range: HistoryRetention, now: Date = Date()) throws -> HistoryReport {
        let endEpoch = Int64(now.timeIntervalSince1970)
        let startDate = range.cutoffDate(now: now)
        let startEpoch = Int64(startDate.timeIntervalSince1970)
        let resolution = range.trendResolution
        let rawTrend = try loadReportTrend(
            startEpoch: startEpoch,
            endEpoch: endEpoch,
            resolution: resolution
        )
        let summary = summarize(rawTrend, requestedSeconds: now.timeIntervalSince(startDate))
        let trend = Self.compactTrend(rawTrend, maximumPoints: 400)
        let applications = try loadApplications(startEpoch: startEpoch, endEpoch: endEpoch)
        let previous = try previousWriteTotal(
            startEpoch: startEpoch,
            endEpoch: endEpoch,
            resolution: resolution
        )
        return HistoryReport(
            range: range,
            start: Date(timeIntervalSince1970: TimeInterval(startEpoch)),
            end: now,
            summary: summary,
            trend: trend,
            applications: applications,
            previousPeriodDiskWriteBytes: previous
        )
    }

    public func storageInfo(configuration: HistoryConfiguration? = nil) -> HistoryStorageInfo {
        let configuration = configuration ?? lastConfiguration
        let databaseBytes = fileSize(fileURL)
        let walBytes = fileSize(fileURL.map { URL(fileURLWithPath: $0.path + "-wal") })
        let shmBytes = fileSize(fileURL.map { URL(fileURLWithPath: $0.path + "-shm") })
        let total = databaseBytes + walBytes + shmBytes
        let budget = configuration.budgetBytes
        let state: HistoryStorageState
        if isPausedForBudget {
            state = .paused
        } else if let lastError {
            state = .unavailable(lastError)
        } else if let lastCompactedStart {
            state = .compacted(start: lastCompactedStart)
        } else if total >= budget * 3 / 4 {
            state = .nearingLimit
        } else {
            state = .normal
        }
        return HistoryStorageInfo(
            databaseBytes: databaseBytes,
            walBytes: walBytes,
            shmBytes: shmBytes,
            budgetBytes: budget,
            lastSavedAt: lastSavedAt,
            state: state
        )
    }

    public func clear() throws {
        do {
            if fileURL != nil {
                let connection = try requireConnection()
                guard sqlite3_wal_checkpoint_v2(
                    connection.handle,
                    nil,
                    SQLITE_CHECKPOINT_TRUNCATE,
                    nil,
                    nil
                ) == SQLITE_OK else {
                    throw databaseError("Unable to checkpoint monitoring history before clearing")
                }
            }

            try connection?.close()
            connection = nil

            if let fileURL {
                for url in [
                    URL(fileURLWithPath: fileURL.path + "-shm"),
                    URL(fileURLWithPath: fileURL.path + "-wal"),
                    fileURL
                ] where fileOperations.fileExists(at: url) {
                    try fileOperations.removeItem(at: url)
                }
            }

            let location: HistoryDatabaseLocation = fileURL.map(HistoryDatabaseLocation.file)
                ?? .memory
            let setup = try Self.openDatabase(
                location: location,
                fileOperations: fileOperations,
                identityProvider: identityProvider
            )
            connection = setup.connection
            resetAfterClear()
            try identityProvider.rotate()
        } catch {
            if connection == nil {
                connection = try? Self.openDatabase(
                    location: fileURL.map(HistoryDatabaseLocation.file) ?? .memory,
                    fileOperations: fileOperations,
                    identityProvider: identityProvider
                ).connection
            }
            lastError = String(describing: error)
            throw error
        }
    }

    private func resetAfterClear() {
        lastSavedAt = nil
        lastError = nil
        lastMaintenanceError = nil
        isPausedForBudget = false
        lastCompactedStart = nil
        dailyIdentityCache.removeAll()
    }

    func setCheckpointOverrideForTesting(
        _ operation: (@Sendable () throws -> Void)?
    ) {
        checkpointOverrideForTesting = operation
    }

    var maintenanceErrorForTesting: String? { lastMaintenanceError }

    var schemaVersionForTesting: Int32 {
        get throws {
            try Self.pragmaInt(on: requireConnection().handle, name: "user_version")
        }
    }

    func applicationWriteTotalForTesting(
        startEpoch: Int64,
        resolution: Int
    ) throws -> UInt64 {
        let statement = try prepare(
            """
            SELECT COALESCE(SUM(write_bytes), 0) FROM app_bucket
            WHERE start_epoch = ? AND resolution_seconds = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind([.integer(startEpoch), .integer(Int64(resolution))], to: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return unsigned(sqlite3_column_int64(statement, 0))
    }

    func dailyApplicationForTesting(
        dayEpoch: Int64,
        identity: String
    ) throws -> (name: String, writeBytes: UInt64)? {
        let statement = try prepare(
            "SELECT name, write_bytes FROM app_daily WHERE day_epoch = ? AND app_id = ?"
        )
        defer { sqlite3_finalize(statement) }
        bind([.integer(dayEpoch), .text(identity)], to: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return (columnText(statement, 0), unsigned(sqlite3_column_int64(statement, 1)))
    }

    func dailyApplicationCountForTesting(dayEpoch: Int64) throws -> Int {
        try rowCount(
            "SELECT COUNT(*) FROM app_daily WHERE day_epoch = ?",
            integers: [dayEpoch]
        )
    }

    static func storagePressureDecision(
        currentSize: Int64,
        budget: Int64
    ) -> (shouldCompact: Bool, canWrite: Bool) {
        let maintenanceHeadroom: Int64 = budget <= 32_000_000 ? 8_000_000 : 12_000_000
        let writeAllowance: Int64 = 512_000
        return (
            shouldCompact: currentSize + maintenanceHeadroom + writeAllowance >= budget,
            canWrite: currentSize + writeAllowance < budget
        )
    }

    public func performRetentionMaintenance(
        configuration: HistoryConfiguration,
        now: Date = Date()
    ) throws -> Bool {
        let nowEpoch = Int64(now.timeIntervalSince1970)
        let cutoff = Int64(configuration.retention.cutoffDate(now: now).timeIntervalSince1970)
        let minuteCutoff = max(cutoff, nowEpoch - 86_400)
        let recentMonth = Int64(
            HistoryRetention.thirtyDays.cutoffDate(now: now).timeIntervalSince1970
        )
        let quarterCutoff = configuration.retention == .oneYear
            ? max(cutoff, recentMonth)
            : cutoff
        let bucketCutoffs = [minuteCutoff, quarterCutoff, cutoff]
        let expired = try rowCount(
            """
            SELECT
              (SELECT COUNT(*) FROM system_bucket WHERE
                (resolution_seconds = 60 AND start_epoch < ?) OR
                (resolution_seconds = 900 AND start_epoch < ?) OR
                (resolution_seconds = 3600 AND start_epoch < ?)) +
              (SELECT COUNT(*) FROM app_bucket WHERE
                (resolution_seconds = 60 AND start_epoch < ?) OR
                (resolution_seconds = 900 AND start_epoch < ?) OR
                (resolution_seconds = 3600 AND start_epoch < ?)) +
              (SELECT COUNT(*) FROM device_bucket WHERE
                (resolution_seconds = 60 AND start_epoch < ?) OR
                (resolution_seconds = 900 AND start_epoch < ?) OR
                (resolution_seconds = 3600 AND start_epoch < ?)) +
              (SELECT COUNT(*) FROM app_daily WHERE day_epoch < ?) +
              EXISTS(SELECT 1 FROM capacity_bucket WHERE first_epoch < ? OR (resolution_seconds = 300 AND first_epoch < ?))
            """,
            integers: bucketCutoffs + bucketCutoffs + bucketCutoffs
                + [localDayEpoch(containing: cutoff), cutoff, quarterCutoff]
        )
        guard expired > 0 else { return false }
        try execute("BEGIN IMMEDIATE")
        do {
            try repairCompletedRollups(endingBefore: nowEpoch)
            try applyRetention(
                nowEpoch: nowEpoch,
                retention: configuration.retention
            )
            try execute("COMMIT")
            commitCount += 1
            try checkpointIfNeeded(configuration: configuration, force: true)
            try Self.protectHistoryFiles(at: fileURL, fileOperations: fileOperations)
            return true
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func insertSystem(_ bucket: HistoryMinuteBucket, resolution: Int) throws {
        try run(
            """
            INSERT OR REPLACE INTO system_bucket
            (start_epoch, resolution_seconds, observed_seconds, disk_observed_seconds,
             disk_read_bytes, disk_write_bytes, cpu_seconds, cpu_observed_seconds, cpu_peak,
             network_observed_seconds, network_receive_bytes, network_send_bytes)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            values: [
                .integer(bucket.startEpoch), .integer(Int64(resolution)),
                .double(bucket.observedSeconds), .double(bucket.diskObservedSeconds),
                .integer(sqliteInteger(bucket.diskReadBytes)),
                .integer(sqliteInteger(bucket.diskWriteBytes)), .double(bucket.cpuSeconds),
                .double(bucket.cpuObservedSeconds), bucket.cpuPeak.map(SQLiteValue.double) ?? .null,
                .double(bucket.networkObservedSeconds),
                .integer(sqliteInteger(bucket.networkReceiveBytes)),
                .integer(sqliteInteger(bucket.networkSendBytes))
            ]
        )
    }

    private func insertApplications(_ bucket: HistoryMinuteBucket) throws {
        let sorted = bucket.applications.sorted { $0.value.activityScore > $1.value.activityScore }
        let limit = HistoryApplicationAggregationPolicy.minuteApplicationLimit
        let keep = sorted.prefix(limit)
        for (identity, app) in keep {
            try insertApplication(identity: identity, app: app, start: bucket.startEpoch, resolution: 60)
        }
        if sorted.count > limit {
            var other = MutableApplicationBucket(name: "Other")
            for (_, app) in sorted.dropFirst(limit) { other.merge(app) }
            try insertApplication(identity: "other", app: other, start: bucket.startEpoch, resolution: 60)
        }
    }

    private func insertApplication(
        identity: String,
        app: MutableApplicationBucket,
        start: Int64,
        resolution: Int
    ) throws {
        try run(
            """
            INSERT OR REPLACE INTO app_bucket
            (start_epoch, resolution_seconds, app_id, name, read_bytes, write_bytes,
             cpu_time_ns, network_receive_bytes, network_send_bytes, unavailable_metrics)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            values: [
                .integer(start), .integer(Int64(resolution)), .text(identity), .text(app.name),
                .integer(try exactSQLiteInteger(app.readBytes)),
                .integer(try exactSQLiteInteger(app.writeBytes)),
                .integer(try exactSQLiteInteger(app.cpuTimeNanoseconds)),
                .integer(try exactSQLiteInteger(app.networkReceiveBytes)),
                .integer(try exactSQLiteInteger(app.networkSendBytes)),
                .integer(app.unavailableMetrics.rawValue)
            ]
        )
    }

    private func upsertDailyApplications(_ bucket: HistoryMinuteBucket) throws {
        let day = localDayEpoch(containing: bucket.startEpoch)
        var dailyIDs = try dailyIdentityCache[day] ?? Set(loadTextColumn(
            "SELECT app_id FROM app_daily WHERE day_epoch = ?",
            values: [.integer(day)]
        ))
        let orderedApplications = bucket.applications.sorted { lhs, rhs in
            let lhsKnown = dailyIDs.contains(lhs.key)
            let rhsKnown = dailyIDs.contains(rhs.key)
            if lhsKnown != rhsKnown { return lhsKnown }
            if lhs.value.activityScore != rhs.value.activityScore {
                return lhs.value.activityScore > rhs.value.activityScore
            }
            return lhs.key < rhs.key
        }
        for (originalIdentity, originalApp) in orderedApplications {
            let trackedIdentityCount = dailyIDs.count - (dailyIDs.contains("other") ? 1 : 0)
            let identity = dailyIDs.contains(originalIdentity)
                || trackedIdentityCount < HistoryApplicationAggregationPolicy.dailyLedgerIdentityLimit
                ? originalIdentity
                : "other"
            var app = originalApp
            if identity == "other" { app.name = "Other" }
            if var existing = try dailyApplication(day: day, identity: identity) {
                existing.merge(app)
                app = existing
            }
            try run(
                """
                INSERT OR REPLACE INTO app_daily
                (day_epoch, app_id, name, read_bytes, write_bytes, cpu_time_ns,
                 network_receive_bytes, network_send_bytes, unavailable_metrics)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                values: [
                    .integer(day), .text(identity), .text(app.name),
                    .integer(try exactSQLiteInteger(app.readBytes)),
                    .integer(try exactSQLiteInteger(app.writeBytes)),
                    .integer(try exactSQLiteInteger(app.cpuTimeNanoseconds)),
                    .integer(try exactSQLiteInteger(app.networkReceiveBytes)),
                    .integer(try exactSQLiteInteger(app.networkSendBytes)),
                    .integer(app.unavailableMetrics.rawValue)
                ]
            )
            dailyIDs.insert(identity)
        }
        dailyIdentityCache[day] = dailyIDs
    }

    private func dailyApplication(
        day: Int64,
        identity: String
    ) throws -> MutableApplicationBucket? {
        let statement = try prepare(
            """
            SELECT name, read_bytes, write_bytes, cpu_time_ns,
                   network_receive_bytes, network_send_bytes, unavailable_metrics
            FROM app_daily WHERE day_epoch = ? AND app_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind([.integer(day), .text(identity)], to: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return MutableApplicationBucket(
            name: columnText(statement, 0),
            readBytes: unsigned(sqlite3_column_int64(statement, 1)),
            writeBytes: unsigned(sqlite3_column_int64(statement, 2)),
            cpuTimeNanoseconds: unsigned(sqlite3_column_int64(statement, 3)),
            networkReceiveBytes: unsigned(sqlite3_column_int64(statement, 4)),
            networkSendBytes: unsigned(sqlite3_column_int64(statement, 5)),
            unavailableMetrics: HistoryApplicationMetricSet(
                rawValue: sqlite3_column_int64(statement, 6)
            )
        )
    }

    private func insertDevices(_ bucket: HistoryMinuteBucket) throws {
        let sorted = bucket.devices.sorted {
            $0.value.writeBytes > $1.value.writeBytes
        }
        for (identity, device) in sorted.prefix(32) {
            try run(
                "INSERT OR REPLACE INTO device_bucket VALUES (?, 60, ?, ?, ?, ?)",
                values: [
                    .integer(bucket.startEpoch), .text(identity), .text(device.name),
                    .integer(sqliteInteger(device.readBytes)),
                    .integer(sqliteInteger(device.writeBytes))
                ]
            )
        }
    }

    private func buildRollups(endingAfter minute: Int64) throws {
        let end = minute + 60
        if end.isMultiple(of: 900) {
            try aggregateAll(start: end - 900, end: end, resolution: 900, source: 60)
        }
        if end.isMultiple(of: 3_600) {
            try aggregateAll(start: end - 3_600, end: end, resolution: 3_600, source: 900)
        }
        try repairCompletedRollups(endingBefore: end)
    }

    private func repairCompletedRollups(endingBefore end: Int64) throws {
        let quarterEnd = end - end % 900
        let repairedQuarters = try repairMissingRollups(
            sourceResolution: 60,
            targetResolution: 900,
            startEpoch: 0,
            endEpoch: quarterEnd
        )

        let hourEnd = end - end % 3_600
        _ = try repairMissingRollups(
            sourceResolution: 900,
            targetResolution: 3_600,
            startEpoch: 0,
            endEpoch: hourEnd
        )

        let affectedHours = Set(repairedQuarters.map {
            Self.alignedDown($0, to: 3_600)
        })
        for hourStart in affectedHours where hourStart < hourEnd {
            try aggregateAll(
                start: hourStart,
                end: hourStart + 3_600,
                resolution: 3_600,
                source: 900
            )
        }
    }

    private func repairMissingRollups(
        sourceResolution: Int,
        targetResolution: Int,
        startEpoch: Int64,
        endEpoch: Int64
    ) throws -> [Int64] {
        guard startEpoch < endEpoch else { return [] }
        let source = try loadTrend(
            startEpoch: startEpoch,
            endEpoch: endEpoch,
            resolution: sourceResolution
        )
        guard !source.isEmpty else { return [] }
        let sourceStarts = Set(source.map {
            Self.alignedDown(Int64($0.timestamp.timeIntervalSince1970), to: targetResolution)
        })
        let existing = try loadTrend(
            startEpoch: startEpoch - Int64(targetResolution),
            endEpoch: endEpoch,
            resolution: targetResolution
        )
        let existingStarts = Set(existing.map { point in
            Self.alignedDown(Int64(point.timestamp.timeIntervalSince1970), to: targetResolution)
        })
        let missingStarts = sourceStarts.subtracting(existingStarts).sorted()

        for groupStart in missingStarts {
            try aggregateAll(
                start: groupStart,
                end: groupStart + Int64(targetResolution),
                resolution: targetResolution,
                source: sourceResolution
            )
        }
        return missingStarts
    }

    private func aggregateAll(start: Int64, end: Int64, resolution: Int, source: Int) throws {
        try aggregateSystem(start: start, end: end, resolution: resolution, source: source)
        try aggregateApplications(start: start, end: end, resolution: resolution, source: source)
        try aggregateDevices(start: start, end: end, resolution: resolution, source: source)
    }

    private func aggregateSystem(start: Int64, end: Int64, resolution: Int, source: Int) throws {
        try run(
            """
            INSERT OR REPLACE INTO system_bucket
            (start_epoch, resolution_seconds, observed_seconds, disk_observed_seconds,
             disk_read_bytes, disk_write_bytes, cpu_seconds, cpu_observed_seconds, cpu_peak,
             network_observed_seconds, network_receive_bytes, network_send_bytes)
            SELECT ?, ?, SUM(observed_seconds), SUM(disk_observed_seconds),
                   SUM(disk_read_bytes), SUM(disk_write_bytes),
                   SUM(cpu_seconds), SUM(cpu_observed_seconds), MAX(cpu_peak),
                   SUM(network_observed_seconds), SUM(network_receive_bytes), SUM(network_send_bytes)
            FROM system_bucket
            WHERE resolution_seconds = ? AND start_epoch >= ? AND start_epoch < ?
            HAVING COUNT(*) > 0
            """,
            values: [.integer(start), .integer(Int64(resolution)), .integer(Int64(source)), .integer(start), .integer(end)]
        )
    }

    private func aggregateApplications(start: Int64, end: Int64, resolution: Int, source: Int) throws {
        let statement = try prepare(
            """
            SELECT app_id, name, read_bytes, write_bytes, cpu_time_ns,
                   network_receive_bytes, network_send_bytes, unavailable_metrics
            FROM app_bucket
            WHERE resolution_seconds = ? AND start_epoch >= ? AND start_epoch < ?
            ORDER BY app_id, start_epoch
            """
        )
        bind([.integer(Int64(source)), .integer(start), .integer(end)], to: statement)
        var grouped: [String: MutableApplicationBucket] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let identity = columnText(statement, 0)
            let row = MutableApplicationBucket(
                name: columnText(statement, 1),
                readBytes: unsigned(sqlite3_column_int64(statement, 2)),
                writeBytes: unsigned(sqlite3_column_int64(statement, 3)),
                cpuTimeNanoseconds: unsigned(sqlite3_column_int64(statement, 4)),
                networkReceiveBytes: unsigned(sqlite3_column_int64(statement, 5)),
                networkSendBytes: unsigned(sqlite3_column_int64(statement, 6)),
                unavailableMetrics: HistoryApplicationMetricSet(
                    rawValue: sqlite3_column_int64(statement, 7)
                )
            )
            if var existing = grouped[identity] {
                existing.merge(row)
                grouped[identity] = existing
            } else {
                grouped[identity] = row
            }
        }
        sqlite3_finalize(statement)
        let rows = grouped.sorted { $0.value.activityScore > $1.value.activityScore }
        try run(
            "DELETE FROM app_bucket WHERE start_epoch = ? AND resolution_seconds = ?",
            values: [.integer(start), .integer(Int64(resolution))]
        )
        let limit = resolution == 900
            ? HistoryApplicationAggregationPolicy.quarterHourApplicationLimit
            : HistoryApplicationAggregationPolicy.hourlyApplicationLimit
        var other = MutableApplicationBucket(name: "Other")
        for (identity, app) in rows where identity == "other" { other.merge(app) }
        let candidates = rows.filter { $0.0 != "other" }
        for (identity, app) in candidates.prefix(limit) {
            try insertApplication(identity: identity, app: app, start: start, resolution: resolution)
        }
        for (_, app) in candidates.dropFirst(limit) { other.merge(app) }
        if other.activityScore > 0 || other.cpuTimeNanoseconds > 0 {
            try insertApplication(identity: "other", app: other, start: start, resolution: resolution)
        }
    }

    private func aggregateDevices(start: Int64, end: Int64, resolution: Int, source: Int) throws {
        try run(
            """
            INSERT OR REPLACE INTO device_bucket
            SELECT ?, ?, device_id, MAX(name), SUM(read_bytes), SUM(write_bytes)
            FROM device_bucket
            WHERE resolution_seconds = ? AND start_epoch >= ? AND start_epoch < ?
            GROUP BY device_id
            """,
            values: [.integer(start), .integer(Int64(resolution)), .integer(Int64(source)), .integer(start), .integer(end)]
        )
    }

    private func applyRetention(nowEpoch: Int64, retention: HistoryRetention) throws {
        let now = Date(timeIntervalSince1970: TimeInterval(nowEpoch))
        let cutoff = Int64(retention.cutoffDate(now: now).timeIntervalSince1970)
        let minuteCutoff = max(cutoff, nowEpoch - 86_400)
        let recentMonth = Int64(
            HistoryRetention.thirtyDays.cutoffDate(now: now).timeIntervalSince1970
        )
        let quarterCutoff = retention == .oneYear ? max(cutoff, recentMonth) : cutoff
        for table in ["system_bucket", "app_bucket", "device_bucket"] {
            try run(
                "DELETE FROM \(table) WHERE (resolution_seconds = 60 AND start_epoch < ?) OR (resolution_seconds = 900 AND start_epoch < ?) OR (resolution_seconds = 3600 AND start_epoch < ?)",
                values: [.integer(minuteCutoff), .integer(quarterCutoff), .integer(cutoff)]
            )
        }
        try retainCapacity(cutoff: cutoff, hourlyBefore: quarterCutoff)
        let cutoffDay = localDayEpoch(containing: cutoff)
        try run("DELETE FROM app_daily WHERE day_epoch < ?", values: [.integer(cutoffDay)])
        dailyIdentityCache = dailyIdentityCache.filter { $0.key >= cutoffDay }
    }

    private func compactApplicationDetail(nowEpoch: Int64, retention: HistoryRetention) throws {
        try run(
            "DELETE FROM app_bucket WHERE resolution_seconds = 60 AND start_epoch < ?",
            values: [.integer(nowEpoch - 6 * 3_600)]
        )
        if retention != .sevenDays {
            try run(
                "DELETE FROM app_bucket WHERE resolution_seconds = 900 AND start_epoch < ?",
                values: [.integer(nowEpoch - 7 * 86_400)]
            )
        }
        if retention == .oneYear {
            try run(
                "DELETE FROM app_bucket WHERE resolution_seconds = 3600 AND start_epoch < ?",
                values: [.integer(nowEpoch - 30 * 86_400)]
            )
        }
        try execute("PRAGMA incremental_vacuum(128)")
    }

    private func isMinuteCommitted(_ startEpoch: Int64) throws -> Bool {
        try rowCount(
            "SELECT COUNT(*) FROM system_bucket WHERE start_epoch = ? AND resolution_seconds = 60",
            integers: [startEpoch]
        ) > 0
    }

    private func loadReportTrend(
        startEpoch: Int64,
        endEpoch: Int64,
        resolution: Int,
        referenceEpoch: Int64? = nil
    ) throws -> [HistoryTrendPoint] {
        let referenceEpoch = referenceEpoch ?? endEpoch
        let minuteStart = max(startEpoch, alignedUp(referenceEpoch - 86_400, to: 900))
        let quarterRetentionStart = Int64(
            HistoryRetention.thirtyDays
                .cutoffDate(now: Date(timeIntervalSince1970: TimeInterval(referenceEpoch)))
                .timeIntervalSince1970
        )
        let quarterStart = max(startEpoch, alignedUp(quarterRetentionStart, to: 3_600))

        var canonical: [HistoryTrendPoint] = []
        let hourlyEnd = min(endEpoch, quarterStart)
        if startEpoch < hourlyEnd {
            canonical.append(contentsOf: try loadTrend(
                startEpoch: startEpoch,
                endEpoch: hourlyEnd,
                resolution: 3_600
            ))
        }

        let quarterRangeStart = max(startEpoch, quarterStart)
        let quarterEnd = min(endEpoch, minuteStart)
        if quarterRangeStart < quarterEnd {
            canonical.append(contentsOf: try loadTrend(
                startEpoch: quarterRangeStart,
                endEpoch: quarterEnd,
                resolution: 900
            ))
        }

        let minuteRangeStart = max(startEpoch, minuteStart)
        if minuteRangeStart < endEpoch {
            canonical.append(contentsOf: try loadTrend(
                startEpoch: minuteRangeStart,
                endEpoch: endEpoch,
                resolution: 60
            ))
        }
        return Self.aggregateTrend(canonical, resolution: resolution)
    }

    private static func aggregateTrend(
        _ points: [HistoryTrendPoint],
        resolution: Int
    ) -> [HistoryTrendPoint] {
        guard resolution > 60, !points.isEmpty else { return points }
        var result: [HistoryTrendPoint] = []
        var group: [HistoryTrendPoint] = []
        var groupKey: Int64?

        func appendGroup(_ group: [HistoryTrendPoint], to result: inout [HistoryTrendPoint]) {
            guard let first = group.first else { return }
            result.append(aggregateTrendPoints(
                group,
                timestamp: first.timestamp,
                startsNewSegment: false
            ))
        }

        for point in points {
            let epoch = Int64(point.timestamp.timeIntervalSince1970)
            let key = epoch - epoch % Int64(resolution)
            if let groupKey, groupKey != key {
                appendGroup(group, to: &result)
                group.removeAll(keepingCapacity: true)
            }
            groupKey = key
            group.append(point)
        }
        appendGroup(group, to: &result)
        return result
    }

    private func alignedUp(_ epoch: Int64, to resolution: Int64) -> Int64 {
        let remainder = epoch % resolution
        return remainder == 0 ? epoch : epoch + resolution - remainder
    }

    private static func alignedDown(_ epoch: Int64, to resolution: Int) -> Int64 {
        epoch - epoch % Int64(resolution)
    }

    private func loadTrend(startEpoch: Int64, endEpoch: Int64, resolution: Int) throws -> [HistoryTrendPoint] {
        let statement = try prepare(
            """
            SELECT start_epoch, observed_seconds, disk_observed_seconds,
                   disk_read_bytes, disk_write_bytes,
                   cpu_seconds, cpu_observed_seconds, cpu_peak,
                   network_observed_seconds, network_receive_bytes, network_send_bytes
            FROM system_bucket
            WHERE resolution_seconds = ? AND start_epoch >= ? AND start_epoch < ?
            ORDER BY start_epoch
            """
        )
        defer { sqlite3_finalize(statement) }
        bind([.integer(Int64(resolution)), .integer(startEpoch), .integer(endEpoch)], to: statement)
        var result: [HistoryTrendPoint] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let observed = sqlite3_column_double(statement, 1)
            let diskObserved = sqlite3_column_double(statement, 2)
            let cpuObserved = sqlite3_column_double(statement, 6)
            let networkObserved = sqlite3_column_double(statement, 8)
            result.append(HistoryTrendPoint(
                timestamp: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 0))),
                duration: observed,
                diskObservedSeconds: diskObserved,
                diskReadBytes: unsigned(sqlite3_column_int64(statement, 3)),
                diskWriteBytes: unsigned(sqlite3_column_int64(statement, 4)),
                networkObservedSeconds: networkObserved,
                networkReceiveBytes: unsigned(sqlite3_column_int64(statement, 9)),
                networkSendBytes: unsigned(sqlite3_column_int64(statement, 10)),
                cpuObservedSeconds: cpuObserved,
                averageCPUPercent: cpuObserved > 0 ? sqlite3_column_double(statement, 5) / cpuObserved * 100 : nil,
                peakCPUPercent: sqlite3_column_type(statement, 7) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 7)
            ))
        }
        return result
    }

    private func summarize(_ trend: [HistoryTrendPoint], requestedSeconds: TimeInterval) -> HistorySummary {
        var read: UInt64 = 0
        var write: UInt64 = 0
        var receive: UInt64 = 0
        var send: UInt64 = 0
        var observed = 0.0
        var diskObserved = 0.0
        var networkObserved = 0.0
        var weightedCPU = 0.0
        var cpuObserved = 0.0
        var peakCPU: Double?
        for point in trend {
            read = read.addingClamped(point.diskReadBytes)
            write = write.addingClamped(point.diskWriteBytes)
            receive = receive.addingClamped(point.networkReceiveBytes)
            send = send.addingClamped(point.networkSendBytes)
            observed += point.duration
            diskObserved += point.diskObservedSeconds
            networkObserved += point.networkObservedSeconds
            if let cpu = point.averageCPUPercent {
                weightedCPU += cpu * point.cpuObservedSeconds
                cpuObserved += point.cpuObservedSeconds
            }
            if let peak = point.peakCPUPercent { peakCPU = max(peakCPU ?? peak, peak) }
        }
        return HistorySummary(
            diskReadBytes: read,
            diskWriteBytes: write,
            networkReceiveBytes: receive,
            networkSendBytes: send,
            averageCPUPercent: cpuObserved > 0 ? weightedCPU / cpuObserved : nil,
            peakCPUPercent: peakCPU,
            observedSeconds: observed,
            coverage: Self.coverage(observed, requestedSeconds: requestedSeconds),
            diskObservedSeconds: diskObserved,
            networkObservedSeconds: networkObserved,
            cpuObservedSeconds: cpuObserved,
            diskCoverage: Self.coverage(diskObserved, requestedSeconds: requestedSeconds),
            networkCoverage: Self.coverage(networkObserved, requestedSeconds: requestedSeconds),
            cpuCoverage: Self.coverage(cpuObserved, requestedSeconds: requestedSeconds)
        )
    }

    private func loadApplications(startEpoch: Int64, endEpoch: Int64) throws -> [HistoryApplicationReport] {
        let startDay = localDayEpoch(containing: startEpoch)
        let endDay = localDayEpoch(containing: endEpoch)
        let statement = try prepare(
            """
            SELECT app_id, name, read_bytes, write_bytes, cpu_time_ns,
                   network_receive_bytes, network_send_bytes, unavailable_metrics
            FROM app_daily WHERE day_epoch >= ? AND day_epoch <= ?
            ORDER BY app_id, day_epoch
            """
        )
        defer { sqlite3_finalize(statement) }
        bind([.integer(startDay), .integer(endDay)], to: statement)
        var grouped: [String: MutableApplicationBucket] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let identity = columnText(statement, 0)
            let row = MutableApplicationBucket(
                name: columnText(statement, 1),
                readBytes: unsigned(sqlite3_column_int64(statement, 2)),
                writeBytes: unsigned(sqlite3_column_int64(statement, 3)),
                cpuTimeNanoseconds: unsigned(sqlite3_column_int64(statement, 4)),
                networkReceiveBytes: unsigned(sqlite3_column_int64(statement, 5)),
                networkSendBytes: unsigned(sqlite3_column_int64(statement, 6)),
                unavailableMetrics: HistoryApplicationMetricSet(
                    rawValue: sqlite3_column_int64(statement, 7)
                )
            )
            if var existing = grouped[identity] {
                existing.merge(row)
                grouped[identity] = existing
            } else {
                grouped[identity] = row
            }
        }
        return grouped.map { identity, app in
            HistoryApplicationReport(
                id: identity, name: app.name, readBytes: app.readBytes,
                writeBytes: app.writeBytes, networkReceiveBytes: app.networkReceiveBytes,
                networkSendBytes: app.networkSendBytes,
                cpuTimeNanoseconds: app.cpuTimeNanoseconds,
                unavailableMetrics: app.unavailableMetrics
            )
        }
        .sorted { lhs, rhs in
            if lhs.writeBytes != rhs.writeBytes { return lhs.writeBytes > rhs.writeBytes }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        .prefix(50)
        .map { $0 }
    }

    private func previousWriteTotal(startEpoch: Int64, endEpoch: Int64, resolution: Int) throws -> UInt64? {
        let duration = endEpoch - startEpoch
        let previousStart = startEpoch - duration
        let trend = try loadReportTrend(
            startEpoch: previousStart,
            endEpoch: startEpoch,
            resolution: resolution,
            referenceEpoch: endEpoch
        )
        return Self.qualifyingPreviousWriteTotal(
            trend,
            requestedSeconds: TimeInterval(duration)
        )
    }

    static func qualifyingPreviousWriteTotal(
        _ trend: [HistoryTrendPoint],
        requestedSeconds: TimeInterval
    ) -> UInt64? {
        let diskObserved = trend.reduce(0) { $0 + $1.diskObservedSeconds }
        guard coverage(diskObserved, requestedSeconds: requestedSeconds) >= 0.7 else { return nil }
        return trend.reduce(UInt64(0)) { $0.addingClamped($1.diskWriteBytes) }
    }

    private static func coverage(
        _ observedSeconds: TimeInterval,
        requestedSeconds: TimeInterval
    ) -> Double {
        requestedSeconds > 0 ? min(1, observedSeconds / requestedSeconds) : 0
    }

    private func checkpointIfNeeded(
        configuration: HistoryConfiguration,
        force: Bool = false
    ) throws {
        guard let fileURL else { return }
        let walURL = URL(fileURLWithPath: fileURL.path + "-wal")
        let hardLimit: Int64 = configuration.budgetBytes <= 32_000_000 ? 4 * 1_024 * 1_024 : 8 * 1_024 * 1_024
        guard force || fileSize(walURL) >= hardLimit else { return }
        let connection = try requireConnection()
        guard sqlite3_wal_checkpoint_v2(connection.handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK else {
            throw databaseError("Unable to checkpoint monitoring history")
        }
    }

    private func rowCount(_ sql: String, integers: [Int64]) throws -> Int {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(integers.map(SQLiteValue.integer), to: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func loadTextColumn(_ sql: String, values: [SQLiteValue]) throws -> [String] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(values, to: statement)
        var result: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { result.append(columnText(statement, 0)) }
        return result
    }

    private func requireConnection() throws -> SQLiteConnection {
        guard let connection else {
            throw HistoryDatabaseError(message: "Monitoring history is not open")
        }
        return connection
    }

    private func execute(_ sql: String) throws {
        try Self.execute(on: requireConnection().handle, sql: sql)
    }

    private static func execute(on handle: OpaquePointer?, sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "SQLite operation failed"
            sqlite3_free(error)
            let code = sqlite3_errcode(handle)
            throw HistoryDatabaseError(
                message: message,
                isRetryable: isRetryableSQLiteCode(code)
            )
        }
    }

    private static func pragmaInt(on handle: OpaquePointer, name: String) throws -> Int32 {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA \(name)", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw HistoryDatabaseError(message: "Unable to read monitoring history schema")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw HistoryDatabaseError(message: "Unable to read monitoring history schema")
        }
        return sqlite3_column_int(statement, 0)
    }

    private static func tableExists(_ name: String, on handle: OpaquePointer) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            handle,
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw HistoryDatabaseError(message: "Unable to inspect monitoring history schema")
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(
            statement,
            1,
            name,
            -1,
            unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        )
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private static func columnExists(
        _ column: String,
        in table: String,
        on handle: OpaquePointer
    ) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw HistoryDatabaseError(message: "Unable to inspect monitoring history columns")
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = sqlite3_column_text(statement, 1) else { continue }
            if String(cString: text) == column { return true }
        }
        return false
    }

    private func run(_ sql: String, values: [SQLiteValue] = []) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(values, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError("SQLite write failed") }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        let connection = try requireConnection()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection.handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw databaseError("SQLite prepare failed") }
        return statement
    }

    private func bind(_ values: [SQLiteValue], to statement: OpaquePointer) {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .integer(let value): sqlite3_bind_int64(statement, index, value)
            case .double(let value): sqlite3_bind_double(statement, index, value)
            case .text(let value):
                sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .null: sqlite3_bind_null(statement, index)
            }
        }
    }

    private func databaseError(_ prefix: String) -> HistoryDatabaseError {
        guard let connection else {
            return HistoryDatabaseError(message: "\(prefix): monitoring history is not open")
        }
        let detail = String(cString: sqlite3_errmsg(connection.handle))
        return HistoryDatabaseError(
            message: "\(prefix): \(detail)",
            isRetryable: Self.isRetryableSQLiteCode(sqlite3_errcode(connection.handle))
        )
    }

    private static func isRetryableSQLiteCode(_ code: Int32) -> Bool {
        let primaryCode = code & 0xFF
        return primaryCode == SQLITE_BUSY
            || primaryCode == SQLITE_LOCKED
            || primaryCode == SQLITE_IOERR
            || primaryCode == SQLITE_INTERRUPT
    }

    private func fileSize(_ url: URL?) -> Int64 {
        guard let url else { return 0 }
        return fileOperations.fileSize(at: url)
    }

    private func totalFileSize() -> Int64 {
        guard let fileURL else { return 0 }
        return fileSize(fileURL)
            + fileSize(URL(fileURLWithPath: fileURL.path + "-wal"))
            + fileSize(URL(fileURLWithPath: fileURL.path + "-shm"))
    }

    private static func protectHistoryFiles(
        at fileURL: URL?,
        fileOperations: any HistoryFileOperating
    ) throws {
        guard let fileURL else { return }
        for url in [
            fileURL,
            URL(fileURLWithPath: fileURL.path + "-wal"),
            URL(fileURLWithPath: fileURL.path + "-shm")
        ] where fileOperations.fileExists(at: url) {
            try fileOperations.setPermissions(0o600, at: url)
        }
    }

    private func columnText(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private func exactSQLiteInteger(_ value: UInt64) throws -> Int64 {
        guard value < UInt64(Int64.max) else {
            throw HistoryDatabaseError(message: "Monitoring history metric exceeded its supported range")
        }
        return Int64(value)
    }

    private func unsigned(_ value: Int64) -> UInt64 { UInt64(max(0, value)) }
    private func sqliteInteger(_ value: UInt64) -> Int64 { Int64(min(value, UInt64(Int64.max))) }

    private func localDayEpoch(containing epoch: Int64) -> Int64 {
        let date = Date(timeIntervalSince1970: TimeInterval(epoch))
        return Int64(Calendar.current.startOfDay(for: date).timeIntervalSince1970)
    }

    static func compactTrend(
        _ points: [HistoryTrendPoint],
        maximumPoints: Int
    ) -> [HistoryTrendPoint] {
        guard points.count > maximumPoints, maximumPoints > 0 else { return points }
        var runs: [[HistoryTrendPoint]] = []
        for point in points {
            if let previous = runs.last?.last {
                let expectedStep = max(previous.duration, point.duration)
                if point.timestamp.timeIntervalSince(previous.timestamp) > expectedStep * 1.8 {
                    runs.append([point])
                } else {
                    runs[runs.count - 1].append(point)
                }
            } else {
                runs.append([point])
            }
        }

        if runs.count > maximumPoints {
            return (0..<maximumPoints).compactMap { outputIndex in
                let lower = outputIndex * runs.count / maximumPoints
                let upper = (outputIndex + 1) * runs.count / maximumPoints
                let group = runs[lower..<max(lower + 1, upper)].flatMap { $0 }
                guard !group.isEmpty else { return nil }
                let preserveTrailingEndpoint = outputIndex == maximumPoints - 1
                return aggregateTrendPoints(
                    group,
                    timestamp: preserveTrailingEndpoint ? group.last!.timestamp : group.first!.timestamp,
                    startsNewSegment: outputIndex > 0
                )
            }
        }

        var groupSize = max(1, Int(ceil(Double(points.count) / Double(maximumPoints))))
        while runs.count <= maximumPoints,
              runs.reduce(0, { $0 + Int(ceil(Double($1.count) / Double(groupSize))) }) > maximumPoints {
            groupSize += 1
        }

        var compacted: [HistoryTrendPoint] = []
        for (runIndex, run) in runs.enumerated() {
            for start in stride(from: 0, to: run.count, by: groupSize) {
                let group = run[start..<min(run.count, start + groupSize)]
                compacted.append(aggregateTrendPoints(
                    Array(group),
                    timestamp: group.first!.timestamp,
                    startsNewSegment: runIndex > 0 && start == 0
                ))
            }
        }
        return compacted
    }

    private static func aggregateTrendPoints(
        _ points: [HistoryTrendPoint],
        timestamp: Date,
        startsNewSegment: Bool
    ) -> HistoryTrendPoint {
        var read: UInt64 = 0
        var write: UInt64 = 0
        var receive: UInt64 = 0
        var send: UInt64 = 0
        var duration = 0.0
        var diskObserved = 0.0
        var networkObserved = 0.0
        var weightedCPU = 0.0
        var cpuObserved = 0.0
        var peakCPU: Double?
        for point in points {
            read = read.addingClamped(point.diskReadBytes)
            write = write.addingClamped(point.diskWriteBytes)
            receive = receive.addingClamped(point.networkReceiveBytes)
            send = send.addingClamped(point.networkSendBytes)
            duration += point.duration
            diskObserved += point.diskObservedSeconds
            networkObserved += point.networkObservedSeconds
            if let cpu = point.averageCPUPercent {
                weightedCPU += cpu * point.cpuObservedSeconds
                cpuObserved += point.cpuObservedSeconds
            }
            if let peak = point.peakCPUPercent { peakCPU = max(peakCPU ?? peak, peak) }
        }
        return HistoryTrendPoint(
            timestamp: timestamp,
            duration: duration,
            diskObservedSeconds: diskObserved,
            diskReadBytes: read,
            diskWriteBytes: write,
            networkObservedSeconds: networkObserved,
            networkReceiveBytes: receive,
            networkSendBytes: send,
            cpuObservedSeconds: cpuObserved,
            averageCPUPercent: cpuObserved > 0 ? weightedCPU / cpuObserved : nil,
            peakCPUPercent: peakCPU,
            startsNewSegment: startsNewSegment
        )
    }

    private enum SQLiteValue {
        case integer(Int64)
        case double(Double)
        case text(String)
        case null
    }

    private static let connectionPragmas = """
    PRAGMA journal_mode=WAL;
    PRAGMA synchronous=NORMAL;
    PRAGMA foreign_keys=ON;
    PRAGMA busy_timeout=2000;
    PRAGMA wal_autocheckpoint=0;
    PRAGMA auto_vacuum=INCREMENTAL;
    """

    private static let currentSchema = """
    CREATE TABLE IF NOT EXISTS system_bucket (
      start_epoch INTEGER NOT NULL, resolution_seconds INTEGER NOT NULL,
      observed_seconds REAL NOT NULL, disk_observed_seconds REAL NOT NULL,
      disk_read_bytes INTEGER NOT NULL,
      disk_write_bytes INTEGER NOT NULL, cpu_seconds REAL NOT NULL,
      cpu_observed_seconds REAL NOT NULL, cpu_peak REAL,
      network_observed_seconds REAL NOT NULL,
      network_receive_bytes INTEGER NOT NULL, network_send_bytes INTEGER NOT NULL,
      PRIMARY KEY (start_epoch, resolution_seconds)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS app_bucket (
      start_epoch INTEGER NOT NULL, resolution_seconds INTEGER NOT NULL,
      app_id TEXT NOT NULL, name TEXT NOT NULL, read_bytes INTEGER NOT NULL,
      write_bytes INTEGER NOT NULL, cpu_time_ns INTEGER NOT NULL,
      network_receive_bytes INTEGER NOT NULL, network_send_bytes INTEGER NOT NULL,
      unavailable_metrics INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (start_epoch, resolution_seconds, app_id)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS app_daily (
      day_epoch INTEGER NOT NULL, app_id TEXT NOT NULL, name TEXT NOT NULL,
      read_bytes INTEGER NOT NULL, write_bytes INTEGER NOT NULL,
      cpu_time_ns INTEGER NOT NULL, network_receive_bytes INTEGER NOT NULL,
      network_send_bytes INTEGER NOT NULL, unavailable_metrics INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (day_epoch, app_id)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS device_bucket (
      start_epoch INTEGER NOT NULL, resolution_seconds INTEGER NOT NULL,
      device_id TEXT NOT NULL, name TEXT NOT NULL, read_bytes INTEGER NOT NULL,
      write_bytes INTEGER NOT NULL,
      PRIMARY KEY (start_epoch, resolution_seconds, device_id)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS capacity_pool (
      id INTEGER PRIMARY KEY, identity TEXT NOT NULL UNIQUE, name TEXT NOT NULL,
      scope INTEGER NOT NULL, startup INTEGER NOT NULL, last_epoch INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS capacity_bucket (
      pool_id INTEGER NOT NULL REFERENCES capacity_pool(id), segment INTEGER NOT NULL,
      resolution_seconds INTEGER NOT NULL, total INTEGER NOT NULL,
      first_epoch INTEGER NOT NULL, last_epoch INTEGER NOT NULL,
      first_free INTEGER NOT NULL, last_free INTEGER NOT NULL,
      min_free INTEGER NOT NULL, max_free INTEGER NOT NULL, samples INTEGER NOT NULL,
      PRIMARY KEY(pool_id, first_epoch)
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS capacity_resolution_time ON capacity_bucket(resolution_seconds,first_epoch);
    CREATE INDEX IF NOT EXISTS system_bucket_resolution_time
      ON system_bucket(resolution_seconds, start_epoch);
    CREATE INDEX IF NOT EXISTS app_daily_time ON app_daily(day_epoch);
    """
}

extension HistoryDatabase {
    private struct ReviewBucket {
        let system: DiskInterval
        var devices: [String: DiskInterval] = [:]

        var balanced: Bool {
            !devices.isEmpty && devices.values.reduce(UInt64(0)) { $0.addingClamped($1.read) } == system.read
                && devices.values.reduce(UInt64(0)) { $0.addingClamped($1.write) } == system.write
        }
    }

    /// An older installation may have repaired only the system summary. Use a
    /// finer breakdown only when it accounts for the entire parent, in both directions.
    public func diskReview(range: DiskReviewRange, now: Date = Date()) throws -> DiskReview {
        try diskReview(from: range.start(endingAt: now), to: now, step: Int64(range.step))
    }

    /// Older activity may only exist at coarser precision. Return the actual
    /// enclosing intervals so the caller can disclose their exact time bounds.
    public func capacityActivity(from start: Date, to end: Date, now: Date = Date()) throws -> CapacityActivity {
        let step: Int64 = start >= now.addingTimeInterval(-86_400) ? 60 :
            (start >= HistoryRetention.thirtyDays.cutoffDate(now: now) ? 900 : 3600)
        let lower = Int64(start.timeIntervalSince1970) / step * step
        let upper = max(lower + step, (Int64(end.timeIntervalSince1970) + step - 1) / step * step)
        let report = try diskReview(from: Date(timeIntervalSince1970: Double(lower)),
                                    to: min(now, Date(timeIntervalSince1970: Double(upper))), step: step)
        let rows = report.totals
        return try CapacityActivity(start: rows.first?.start, end: rows.last?.end,
                                    comparison: report.compare(rows[...], historical: true),
                                    writers: concurrentWriters(in: rows))
    }

    private func diskReview(from start: Date, to now: Date, step: Int64) throws -> DiskReview {
        let lower = Int64(start.timeIntervalSince1970)
        let upper = Int64(now.timeIntervalSince1970)
        var layers: [Int64: [Int64: ReviewBucket]] = [:]
        var occupied = Set<Int64>()
        var devices: [String: ReviewDevice] = [:]
        let query = try prepare("""
            SELECT s.start_epoch,s.resolution_seconds,s.disk_read_bytes,s.disk_write_bytes,
                   d.device_id,d.name,d.read_bytes,d.write_bytes,s.disk_observed_seconds
            FROM system_bucket s LEFT JOIN device_bucket d
              USING (start_epoch,resolution_seconds)
            WHERE s.start_epoch >= ? AND s.start_epoch+s.resolution_seconds <= ?
              AND s.resolution_seconds <= ? AND s.disk_observed_seconds > 0
            ORDER BY s.start_epoch
            """)
        defer { sqlite3_finalize(query) }
        bind([.integer(lower), .integer(upper), .integer(step)], to: query)
        var status = sqlite3_step(query)
        while status == SQLITE_ROW {
            try Task.checkCancellation()
            let epoch = sqlite3_column_int64(query, 0)
            let width = sqlite3_column_int64(query, 1)
            occupied.insert(epoch - epoch % step)
            let start = Date(timeIntervalSince1970: Double(epoch))
            let end = start.addingTimeInterval(Double(width))
            if layers[width]?[epoch] == nil {
                let point = DiskInterval(start: start, end: end, read: unsigned(sqlite3_column_int64(query, 2)),
                                         write: unsigned(sqlite3_column_int64(query, 3)), observedSeconds: sqlite3_column_double(query, 8))
                layers[width, default: [:]][epoch] = ReviewBucket(system: point)
            }
            if sqlite3_column_type(query, 4) != SQLITE_NULL {
                let id = columnText(query, 4)
                if devices[id].map({ $0.lastSeen < end }) ?? true {
                    devices[id] = ReviewDevice(id: id, name: columnText(query, 5), lastSeen: end)
                }
                layers[width]?[epoch]?.devices[id] = DiskInterval(start: start, end: end,
                    read: unsigned(sqlite3_column_int64(query, 6)), write: unsigned(sqlite3_column_int64(query, 7)),
                    observedSeconds: sqlite3_column_double(query, 8))
            }
            status = sqlite3_step(query)
        }
        guard status == SQLITE_DONE else { throw databaseError("SQLite review failed") }

        func resolve(_ epoch: Int64, _ width: Int64) -> [ReviewBucket] {
            let parent = layers[width]?[epoch]
            if let parent, parent.balanced { return [parent] }
            if width == 60 { return parent.map { [$0] } ?? [] }
            let next: Int64 = width == 3_600 ? 900 : 60
            let parts = stride(from: epoch, to: epoch + width, by: Int(next)).flatMap { resolve($0, next) }
            guard let parent else { return parts }
            guard !parts.isEmpty, parts.allSatisfy(\.balanced),
                  parts.reduce(UInt64(0), { $0.addingClamped($1.system.read) }) == parent.system.read,
                  parts.reduce(UInt64(0), { $0.addingClamped($1.system.write) }) == parent.system.write
            else { return [parent] }
            return parts
        }

        var totals: [DiskInterval] = []
        var samples: [String: [DiskInterval]] = [:]
        var unresolved = 0
        for t in occupied.sorted() {
            try Task.checkCancellation()
            for bucket in resolve(t, step) {
                guard bucket.balanced else {
                    let row = bucket.system
                    totals.append(DiskInterval(start: row.start, end: row.end, read: row.read, write: row.write,
                                               observedSeconds: row.observedSeconds, reconciled: false))
                    unresolved += 1
                    continue
                }
                totals.append(bucket.system)
                for (id, row) in bucket.devices { samples[id, default: []].append(row) }
            }
        }
        return DiskReview(devices: devices.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) },
                          totals: totals, samples: samples, end: now, unresolved: unresolved)
    }

    /// Only use the app buckets matching the selected intervals. These are
    /// compact, system-wide observations and never a division of device bytes.
    public func concurrentWriters(in intervals: [DiskInterval]) throws -> [ConcurrentWriter] {
        guard let first = intervals.first, let last = intervals.last else { return [] }
        let resolution = Dictionary(intervals.map {
            (Int64($0.start.timeIntervalSince1970), Int64($0.end.timeIntervalSince($0.start)))
        }, uniquingKeysWith: { first, _ in first })
        let query = try prepare("""
            SELECT start_epoch,resolution_seconds,app_id,name,write_bytes FROM app_bucket
            WHERE start_epoch >= ? AND start_epoch < ? AND write_bytes > 0 AND app_id != 'other'
              AND (unavailable_metrics & ?) = 0
            """)
        defer { sqlite3_finalize(query) }
        bind([.integer(Int64(first.start.timeIntervalSince1970)), .integer(Int64(last.end.timeIntervalSince1970)),
              .integer(Int64(HistoryApplicationMetricSet.write.rawValue))], to: query)
        var totals: [String: (String, UInt64)] = [:]
        var status = sqlite3_step(query)
        while status == SQLITE_ROW {
            try Task.checkCancellation()
            if resolution[sqlite3_column_int64(query, 0)] == sqlite3_column_int64(query, 1) {
                let key = columnText(query, 2)
                let value = unsigned(sqlite3_column_int64(query, 4))
                totals[key] = (columnText(query, 3), (totals[key]?.1 ?? 0).addingClamped(value))
            }
            status = sqlite3_step(query)
        }
        guard status == SQLITE_DONE else { throw databaseError("SQLite activity query failed") }
        return ConcurrentWriter.leaders(totals)
    }
}

extension HistoryDatabase {
    private func insertCapacity(_ observations: [CapacityObservation]) throws {
        for observation in observations where observation.reading.valid {
            let reading = observation.reading
            let identity = identityProvider.capacityIdentity(reading.identity)
            try run("""
                INSERT INTO capacity_pool(identity,name,scope,startup,last_epoch) VALUES(?,?,?,?,?)
                ON CONFLICT(identity) DO UPDATE SET name=excluded.name, startup=excluded.startup, last_epoch=excluded.last_epoch
                WHERE excluded.last_epoch >= last_epoch
                """, values: [.text(identity), .text(reading.name), .integer(Int64(reading.scope.rawValue)),
                              .integer(reading.startup ? 1 : 0), .integer(observation.epoch)])
            let available = SQLiteValue.integer(reading.available)
            try run("""
                INSERT INTO capacity_bucket(pool_id,segment,resolution_seconds,total,first_epoch,last_epoch,
                                            first_free,last_free,min_free,max_free,samples)
                SELECT id,?,300,?,?,?,?,?,?,?,1 FROM capacity_pool WHERE identity=?
                ON CONFLICT(pool_id,first_epoch) DO NOTHING
                """, values: [.integer(observation.segment), .integer(reading.total),
                              .integer(observation.epoch), .integer(observation.epoch),
                              available, available, available, available, .text(identity)])
        }
    }

    /// Only age out the fine rows after folding their endpoints and extrema in
    /// this same transaction. Separate sessions in the same hour stay separate.
    private func retainCapacity(cutoff: Int64, hourlyBefore: Int64) throws {
        for resolution: Int64 in [300, 3600] {
            try run("DELETE FROM capacity_bucket WHERE resolution_seconds=? AND first_epoch<?",
                    values: [.integer(resolution), .integer(cutoff)])
        }
        try run("DELETE FROM capacity_pool WHERE last_epoch<?", values: [.integer(cutoff)])
        guard hourlyBefore > cutoff, try rowCount(
            "SELECT EXISTS(SELECT 1 FROM capacity_bucket WHERE resolution_seconds=300 AND first_epoch<?)",
            integers: [hourlyBefore]) > 0 else { return }
        try run("""
            WITH hours AS MATERIALIZED (
                SELECT pool_id,segment,total,MIN(first_epoch) AS first,MAX(first_epoch) AS last,
                       MIN(min_free) AS low,MAX(max_free) AS high,SUM(samples) AS count
                FROM capacity_bucket WHERE resolution_seconds=300 AND first_epoch<?
                GROUP BY pool_id,segment,total,first_epoch/3600,date(first_epoch,'unixepoch','localtime')
            )
            UPDATE capacity_bucket AS b SET resolution_seconds=3600,
                last_epoch=z.last_epoch,last_free=z.last_free,min_free=h.low,max_free=h.high,samples=h.count
            FROM hours h JOIN capacity_bucket z ON z.pool_id=h.pool_id AND z.first_epoch=h.last
            WHERE b.pool_id=h.pool_id AND b.first_epoch=h.first
            """, values: [.integer(hourlyBefore)])
        try run("DELETE FROM capacity_bucket WHERE resolution_seconds=300 AND first_epoch<?", values: [.integer(hourlyBefore)])
    }

    public func capacityReport(poolID: String?, range: CapacityRange, now: Date = Date()) throws -> CapacityReport {
        let end = Int64(now.timeIntervalSince1970)
        let start = Int64(range.start(endingAt: now).timeIntervalSince1970)
        let menu = try prepare("""
            SELECT identity,name,scope,startup,last_epoch FROM capacity_pool
            ORDER BY startup DESC,last_epoch DESC,scope,name,identity
            """)
        defer { sqlite3_finalize(menu) }
        var pools: [CapacityPool] = []
        var status = sqlite3_step(menu)
        while status == SQLITE_ROW {
            try Task.checkCancellation()
            if let scope = CapacityScope(rawValue: Int(sqlite3_column_int(menu, 2))) {
                pools.append(.init(id: columnText(menu, 0), name: columnText(menu, 1), scope: scope,
                                   startup: sqlite3_column_int(menu, 3) != 0,
                                   lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(menu, 4))))
            }
            status = sqlite3_step(menu)
        }
        guard status == SQLITE_DONE else { throw databaseError("SQLite capacity catalog failed") }
        let selected = pools.first { $0.id == poolID } ?? pools.first
        var rows: [CapacityBucket] = []
        if let selected {
            let query = try prepare("""
                SELECT segment,total,first_epoch,last_epoch,first_free,last_free,min_free,max_free,samples
                FROM capacity_bucket WHERE pool_id=(SELECT id FROM capacity_pool WHERE identity=?)
                  AND first_epoch>=? AND last_epoch<=? ORDER BY first_epoch
                """)
            defer { sqlite3_finalize(query) }
            bind([.text(selected.id), .integer(start), .integer(end)], to: query)
            status = sqlite3_step(query)
            while status == SQLITE_ROW {
                try Task.checkCancellation()
                let row = CapacityBucket(segment: sqlite3_column_int64(query, 0), total: sqlite3_column_int64(query, 1),
                    first: sqlite3_column_int64(query, 2), last: sqlite3_column_int64(query, 3),
                    firstFree: sqlite3_column_int64(query, 4), lastFree: sqlite3_column_int64(query, 5),
                    minimum: sqlite3_column_int64(query, 6), maximum: sqlite3_column_int64(query, 7),
                    samples: Int(sqlite3_column_int64(query, 8)))
                if row.valid { rows.append(row) }
                status = sqlite3_step(query)
            }
            guard status == SQLITE_DONE else { throw databaseError("SQLite capacity trend failed") }
        }
        return CapacityReport(pools: pools, selected: selected, range: range, now: now, rows: rows)
    }
}
