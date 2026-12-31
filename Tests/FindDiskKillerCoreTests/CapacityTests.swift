import Foundation
import SQLite3
import Testing
@testable import FindDiskKillerCore

private func reading(_ available: Int64, id: String = "test", total: Int64 = 10000) -> CapacityReading {
    .init(identity: id, name: "Backup", scope: .container, startup: false, total: total, available: available)
}

private func activity(_ date: Date) -> HistorySample {
    HistorySample(timestamp: date, duration: 60, diskReadBytes: 1, diskWriteBytes: 2, cpuPercent: nil,
                  networkReceiveBytes: 0, networkSendBytes: 0, applications: [],
                  devices: [.init(identity: "drive", name: "SSD", readBytes: 1, writeBytes: 2)])
}

@Test func capacityResolvesSharedAPFSAndConstrainedVolumesWithoutMergingNames() throws {
    let a = UUID(), b = UUID(), c = UUID(), d = UUID()
    let mounts: [CapacitySampler.Mount] = [
        .init(device: "disk2s1", uuid: a, name: "Boot", startup: true, apfs: true, total: 1000, available: 500),
        .init(device: "disk2s2", uuid: b, name: "Backup", startup: false, apfs: true, total: 1000, available: 500),
        .init(device: "disk3s1", uuid: c, name: "Backup", startup: false, apfs: false, total: 2000, available: 0),
        .init(device: "disk4s1", uuid: d, name: "Image", startup: false, apfs: false, total: 2000, available: 123)
    ]
    func resolve(_ pool: UUID, _ bsd: String = "disk0s2") throws -> [CapacityReading] {
        let container: [String: Any] = ["APFSContainerUUID": pool.uuidString, "CapacityCeiling": 1000,
            "CapacityFree": 490, "PhysicalStores": [["DeviceIdentifier": bsd]], "Volumes": [
                ["DeviceIdentifier": "disk2s1", "APFSVolumeUUID": a.uuidString],
                ["DeviceIdentifier": "disk2s2", "APFSVolumeUUID": b.uuidString, "CapacityQuota": 200, "CapacityInUse": 170]
            ]]
        let data = try PropertyListSerialization.data(fromPropertyList: ["Containers": [container]], format: .xml, options: 0)
        return CapacitySampler.resolve(mounts: mounts, physical: ["disk0", "disk3"], inventory: data)
    }
    let id = UUID(), records = try resolve(id)
    #expect(records.count == 3)
    #expect(records.first { $0.startup }?.available == 490)
    #expect(records.first { $0.scope == .constrainedVolume }?.available == 30)
    #expect(records.first { $0.scope == .volume }?.available == 0)
    #expect(try resolve(id, "disk4s1").count == 1)
    #expect(try resolve(UUID()).first { $0.startup }?.identity != records.first { $0.startup }?.identity)
    #expect(CapacitySampler.resolve(mounts: mounts, physical: ["disk0"], inventory: nil).isEmpty)
}

@Test func capacityTimelineSeparatesSleepDisconnectAndResize() throws {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var series = CapacityTimeline()
    #expect((series.isDue(at: start, uptime: 1, volumes: [], disks: [])) == true)
    let first = try #require(series.observe([reading(100)], at: start).first)
    #expect((!series.isDue(at: start.addingTimeInterval(60), uptime: 61, volumes: [], disks: [])) == true)
    #expect((series.isDue(at: start.addingTimeInterval(180), uptime: 62, volumes: [], disks: [])) == true)
    let second = try #require(series.observe([reading(80)], at: start.addingTimeInterval(180)).first)
    #expect(second.segment != first.segment)
    let third = try #require(series.observe([reading(70)], at: start.addingTimeInterval(480)).first)
    #expect(second.segment == third.segment)
    let fourth = try #require(series.observe([reading(70, total: 500)], at: start.addingTimeInterval(780)).first)
    #expect(fourth.segment != third.segment)
    #expect(series.observe([reading(-1), reading(12345)], at: start.addingTimeInterval(1080)).isEmpty)
    #expect(series.observe([reading(65, total: 500)], at: start.addingTimeInterval(1140)).first?.segment != fourth.segment)
}

@Test func capacityRetentionPreservesHourlyExtremaAndGapsAndClearsHistory() async throws {
    let db = try HistoryDatabase(location: .memory)
    let config = HistoryConfiguration(isEnabled: true, retention: .oneYear, savesApplicationActivity: false)
    let recorder = HistoryRecorder(database: db, configuration: config)
    let t: Int64 = 1_800_000_000
    for (index, free) in [900, 200, 950, 600, 800, 700].enumerated() {
        let epoch = t + Int64(index * 300)
        await recorder.record(activity(Date(timeIntervalSince1970: Double(epoch))), capacity: [
            .init(reading: reading(Int64(free)), epoch: epoch, segment: index < 4 ? 1 : 2),
            .init(reading: reading(0, id: "other"), epoch: epoch, segment: 10)
        ])
    }
    await recorder.flush()
    let date = Date(timeIntervalSince1970: Double(t + 1800))
    let catalog = try await db.capacityReport(poolID: nil, range: .day, now: date)
    #expect(catalog.pools.count == 2)
    let other = try #require(catalog.pools.last?.id)
    let fine = try await db.capacityReport(poolID: catalog.rows.first?.lastFree == 900 ? nil : other, range: .day, now: date)
    #expect(fine.rows.count == 6)
    #expect(fine.peakUtilization == 0.98)
    #expect(fine.sampleCount == 6)
    #expect(fine.growth(in: 0...3) == 300)
    #expect(fine.hasGap(in: 0...5))
    #expect(fine.changes.first?.growth == -750)
    #expect(fine.changes.allSatisfy { !fine.hasGap(in: $0.span) })
    let future = date.addingTimeInterval(35 * 86400)
    _ = try await db.performRetentionMaintenance(configuration: config, now: future)
    let coarse = try await db.capacityReport(poolID: fine.selected?.id, range: .year, now: future)
    #expect(coarse.rows.map(\.samples) == [4, 2])
    #expect(coarse.peakUtilization == fine.peakUtilization)
    #expect(coarse.sampleCount == fine.sampleCount)
    #expect(coarse.rows.first?.minimum == 200)
    #expect(coarse.rows.first?.maximum == 950)
    #expect(coarse.rows.first?.firstFree == 900)
    #expect(coarse.rows.first?.lastFree == 600)
    #expect(coarse.hasGap(in: 0...1))
    #expect(coarse.growth(in: 0...1) == 200)
    _ = try await db.performRetentionMaintenance(configuration: .init(retention: .sevenDays), now: future)
    #expect(try await db.capacityReport(poolID: nil, range: .year, now: future).pools.isEmpty)
    await recorder.updateConfiguration(.init(isEnabled: false))
    await recorder.record(activity(future), capacity: [.init(reading: reading(800), epoch: Int64(future.timeIntervalSince1970), segment: 1)])
    await recorder.flush()
    #expect(try await db.capacityReport(poolID: nil, range: .year, now: future).rows.isEmpty)
}

@MainActor @Test func capacityLiveMonitorSamplesWithoutSpaceView() async throws {
    guard ProcessInfo.processInfo.environment["FDK_CAPACITY_LIVE"] == "1" else { return }
    let db = try HistoryDatabase(location: .memory)
    let recorder = HistoryRecorder(database: db)
    let sampler = SystemSampler()
    let snapshot = await sampler.collect()
    #expect(snapshot.volumeSamples.isEmpty)
    let store = MonitorStore(historyRecorder: recorder)
    store.ingest(snapshot)
    store.ingest(await sampler.collect())
    await store.flushHistory()
    let report = try await db.capacityReport(poolID: nil, range: .day)
    print("Capacity live physical disks", snapshot.disks.filter(\.isPhysical).count,
          "pools", report.pools.count, "startup", report.selected?.startup == true)
    #expect(report.selected?.startup == true)
    #expect(report.rows.first?.valid == true)
    let queued = recorder.generation
    try await recorder.clear()
    await recorder.recordMonitoring(activity(snapshot.date), uptime: snapshot.uptime, volumes: snapshot.volumes,
                                    disks: snapshot.disks, generation: queued)
    await store.flushHistory()
    await recorder.updateConfiguration(.init(isEnabled: false))
    store.ingest(await sampler.collect())
    await store.flushHistory()
    #expect(try await db.capacityReport(poolID: nil, range: .day).pools.isEmpty)
}

@Test func capacityForecastRequiresFreshConsistentCompleteDays() throws {
    let calendar = Calendar.current
    let now = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
    let start = try #require(calendar.date(byAdding: .day, value: -14, to: now))
    let count = Int(now.timeIntervalSince(start) / 300)
    func series(skip: Int? = nil, cleanup: Int? = nil, resize: Int? = nil, delay: Double = 0) -> CapacityReport {
        var rows: [CapacityBucket] = []
        for i in 0...count {
            if let skip, (skip..<(skip + 100)).contains(i) { continue }
            let epoch = Int64(start.timeIntervalSince1970) + Int64(i * 300)
            let free = Int64(50_000 - i + ((cleanup ?? Int.max) <= i ? 2_000 : 0))
            rows.append(.init(segment: 1, total: resize == i ? 200_000 : 100_000, first: epoch, last: epoch,
                              firstFree: free, lastFree: free, minimum: free, maximum: free, samples: 1))
        }
        return CapacityReport(pools: [], selected: nil, range: .month, now: now.addingTimeInterval(delay), rows: rows)
    }
    let steady = series()
    #expect(steady.forecastDays != nil)
    #expect(steady.dailyGrowth == 288)
    #expect(steady.largestDay != nil)
    #expect(series(skip: 900).forecastDays == nil)
    #expect(series(cleanup: count).forecastDays == nil)
    #expect(series(delay: 601).forecastDays == nil)
    let resized = series(resize: 1200)
    #expect(resized.forecastDays == nil)
    #expect(resized.dailyGrowth == nil)
    #expect(resized.growth(in: 1199...1201) == nil)
    #expect(resized.changes.allSatisfy { resized.growth(in: $0.span) == $0.growth })
}

@Test func capacityHourlyChangesIncludeBoundariesAndMatchSelection() {
    let rows: [CapacityBucket] = [900, 150, 300].enumerated().map { i, value in
        let epoch = Int64(i * 3600)
        let free = Int64(value)
        return .init(segment: 1, total: 1000, first: epoch, last: epoch + 3300,
                     firstFree: free, lastFree: free - 1, minimum: free - 1, maximum: free, samples: 12)
    }
    let report = CapacityReport(pools: [], selected: nil, range: .year, now: Date(), rows: rows)
    #expect(report.changes.first?.growth == 751)
    #expect(report.changes.allSatisfy { report.growth(in: $0.span) == $0.growth })
}

@Test func capacityMigratesV3WithoutBackfillAndPersistsOnlyKeyedIdentity() async throws {
    let folder = ProcessInfo.processInfo.environment["FDK_REVIEW_TEST_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    let root = (folder ?? FileManager.default.temporaryDirectory).appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "history.sqlite3")
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    do {
        let original = try HistoryDatabase(location: .file(url))
        let recorder = HistoryRecorder(database: original)
        await recorder.record(activity(date))
        await recorder.flush()
    }
    var handle: OpaquePointer?
    try #require(sqlite3_open(url.path, &handle) == SQLITE_OK)
    let sql = "DROP TABLE capacity_bucket; DROP TABLE capacity_pool; PRAGMA user_version = 3;"
    let status = sqlite3_exec(handle, sql, nil, nil, nil)
    sqlite3_close(handle)
    try #require(status == SQLITE_OK)
    let now = date.addingTimeInterval(600)
    let raw = UUID().uuidString
    let id: String
    do {
        let migrated = try HistoryDatabase(location: .file(url))
        #expect(try await migrated.schemaVersionForTesting == 4)
        #expect(try await migrated.report(range: .sevenDays, now: now).summary.diskWriteBytes == 2)
        #expect(try await migrated.capacityReport(poolID: nil, range: .day, now: now).rows.isEmpty)
        let recorder = HistoryRecorder(database: migrated)
        let time = date.addingTimeInterval(300)
        await recorder.record(activity(time), capacity: [
            .init(reading: reading(900, id: raw), epoch: Int64(time.timeIntervalSince1970), segment: 1)
        ])
        await recorder.flush()
        let report = try await migrated.capacityReport(poolID: nil, range: .day, now: now)
        id = try #require(report.selected?.id)
        #expect(!id.contains(raw))
        #expect(id.hasPrefix("hmac:"))
    }
    let reopened = try HistoryDatabase(location: .file(url))
    let report = try await reopened.capacityReport(poolID: id, range: .year, now: now)
    #expect(report.rows.count == 1)
    #expect(report.selected?.id == id)
    #expect(report.rows.first?.lastFree == 900)
    try await reopened.clear()
    #expect(try await reopened.capacityReport(poolID: id, range: .year, now: now).pools.isEmpty)
}

@Test func capacityActivityUsesOneResolutionAndReportsEnclosingIntervals() async throws {
    let db = try HistoryDatabase(location: .memory)
    let config = HistoryConfiguration(isEnabled: true, retention: .oneYear)
    let recorder = HistoryRecorder(database: db, configuration: config)
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    for i in 0..<60 {
        let sample = HistorySample(timestamp: date.addingTimeInterval(Double(i * 60)), duration: 60,
            diskReadBytes: 1, diskWriteBytes: 2, cpuPercent: nil, networkReceiveBytes: 0, networkSendBytes: 0,
            applications: [.init(identity: "demo", name: "Demo", readBytes: 0, writeBytes: 3, cpuTimeNanoseconds: 0,
                                 networkReceiveBytes: 0, networkSendBytes: 0)],
            devices: [.init(identity: "drive", name: "SSD", readBytes: 1, writeBytes: 2)])
        await recorder.record(sample)
    }
    await recorder.flush()
    for (days, minutes) in [(0, 5), (2, 15), (35, 60)] {
        let now = date.addingTimeInterval(Double(days * 86400 + 3600))
        _ = try await db.performRetentionMaintenance(configuration: config, now: now)
        let detail = try await db.capacityActivity(from: date, to: date.addingTimeInterval(300), now: now)
        #expect(detail.start == date)
        #expect(detail.end == date.addingTimeInterval(Double(minutes * 60)))
        #expect(detail.comparison.first?.write == UInt64(2 * minutes))
        #expect(detail.writers.first?.bytes == UInt64(3 * minutes))
    }
}

/// Opt-in only. The caller supplies an isolated run directory on an external APFS volume.
@Test func capacityExternalWriteAndRemoval() async throws {
    guard let folder = ProcessInfo.processInfo.environment["FDK_CAPACITY_PROBE"] else { return }
    let root = URL(fileURLWithPath: folder, isDirectory: true).resolvingSymlinksInPath()
    let snapshot = await SystemSampler().collect()
    let volume = try #require(VolumePathResolver.bestMatch(for: root.path, in: snapshot.volumes))
    try #require(volume.mountPath != "/" && volume.isLocal && volume.isWritable)
    let directory = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "allocation")
    let db = try HistoryDatabase(location: .memory)
    let recorder = HistoryRecorder(database: db)
    let initial = Int64(snapshot.date.timeIntervalSince1970) / 300 * 300 - 600
    func observe(_ step: Int64) async throws -> Int64 {
        let now = Date(timeIntervalSince1970: Double(initial + 300 * step))
        await recorder.recordMonitoring(activity(now), uptime: snapshot.uptime + Double(step * 300),
                                        volumes: [volume], disks: snapshot.disks, generation: recorder.generation)
        await recorder.flush()
        let report = try await db.capacityReport(poolID: nil, range: .day)
        try #require(report.rows.count == Int(step + 1))
        try #require(report.selected?.scope == .container)
        return try #require(report.rows.last?.lastFree)
    }
    let before = try await observe(0)
    let size = 32 * 1024 * 1024
    try Data(repeating: 0x51, count: size).write(to: file, options: .withoutOverwriting)
    let handle = try FileHandle(forWritingTo: file)
    try handle.synchronize()
    try handle.close()
    try await Task.sleep(for: .seconds(1))
    let after = try await observe(1)
    try FileManager.default.removeItem(at: file)
    try await Task.sleep(for: .seconds(1))
    let removed = try await observe(2)
    print("Capacity APFS controlled write", size, "observed growth", before - after, "observed recovery", removed - after)
    #expect(before > after)
    #expect(removed > after)
}
