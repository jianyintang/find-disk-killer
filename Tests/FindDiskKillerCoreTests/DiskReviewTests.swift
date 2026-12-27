import Darwin
import Foundation
import SQLite3
import Testing
@testable import FindDiskKillerCore

private var reviewTestRoot: URL {
    if let directory = ProcessInfo.processInfo.environment["FDK_REVIEW_TEST_ROOT"] {
        return URL(fileURLWithPath: directory, isDirectory: true)
    }
    return FileManager.default.temporaryDirectory
}

private let hour: Int64 = 1_800_000_000

private func reviewSample(_ minute: Int) -> HistorySample {
    HistorySample(timestamp: Date(timeIntervalSince1970: Double(hour) + Double(minute * 60 + 50)),
        duration: 50, diskReadBytes: 5, diskWriteBytes: 10, cpuPercent: nil,
        networkReceiveBytes: 0, networkSendBytes: 0,
        applications: [.init(identity: "a", name: "Worker", readBytes: 2, writeBytes: 12, cpuTimeNanoseconds: 0,
                             networkReceiveBytes: 0, networkSendBytes: 0)],
        devices: [.init(identity: "one", name: "SSD", readBytes: 1, writeBytes: 8),
                  .init(identity: "two", name: "SSD", readBytes: 4, writeBytes: 2)])
}

private func reviewSQL(_ file: URL, _ sql: String) throws -> Int64 {
    var db: OpaquePointer?
    try #require(sqlite3_open(file.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    try #require(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
    defer { sqlite3_finalize(stmt) }
    let status = sqlite3_step(stmt)
    try #require(status == SQLITE_ROW || status == SQLITE_DONE)
    return status == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
}

@Test func diskReviewRepairsMissedBoundariesAndReconcilesLegacyRows() async throws {
    let root = reviewTestRoot.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("review.sqlite3")
    let db = try HistoryDatabase(location: .file(url))
    let recorder = HistoryRecorder(database: db)
    let now = Date(timeIntervalSince1970: Double(hour + 180 * 60))
    let started = ContinuousClock.now
    for minute in 0..<180 where ![14, 59, 134].contains(minute) { await recorder.record(reviewSample(minute)) }
    await recorder.flush()
    print("177 disk review commits", ContinuousClock.now - started)
    for resolution in [60, 900, 3600] {
        let value = try reviewSQL(url, "SELECT SUM(write_bytes) FROM device_bucket WHERE resolution_seconds=\(resolution)")
        #expect(value == 1770)
    }
    #expect(await db.commitCount == 177)
    let month = try await db.diskReview(range: .month, now: now)
    var latencies: [Duration] = []
    for _ in 0..<25 {
        let before = ContinuousClock.now
        let result = try await db.diskReview(range: .month, now: now)
        latencies.append(ContinuousClock.now - before)
        #expect(result.totals == month.totals)
    }
    latencies.sort()
    print("30-day query, 177 populated minutes, n=25 p50", latencies[12], "p95", latencies[23])
    #expect(await db.commitCount == 177)
    #expect(month.devices.count == 2)
    #expect(month.totals.count == 3)
    #expect(month.intervals(for: "one").reduce(0) { $0 + $1.write } == 1416)
    #expect(month.intervals(for: "two").reduce(0) { $0 + $1.read } == 708)
    #expect(month.unresolved == 0)
    let firstHour = try #require(month.totals.first)
    #expect(try await db.concurrentWriters(in: [firstHour]).first?.bytes == 58 * 12)
    _ = try reviewSQL(url, "DELETE FROM device_bucket WHERE resolution_seconds=3600 AND device_id='one'")
    let restored = try await db.diskReview(range: .month, now: now)
    #expect(restored.unresolved == 0)
    #expect(restored.intervals(for: "one").reduce(0) { $0 + $1.write } == 1416)
    _ = try reviewSQL(url, "DELETE FROM device_bucket WHERE resolution_seconds<3600 AND start_epoch<\(hour+3600)")
    let incomplete = try await db.diskReview(range: .month, now: now)
    #expect(incomplete.unresolved == 1)
    #expect(incomplete.intervals(for: "two").reduce(0) { $0 + $1.write } == 238)
    #expect(incomplete.totals.reduce(0) { $0 + $1.write } == 1770)
    await recorder.record(reviewSample(180))
    await recorder.flush()
    let tail = try await db.diskReview(range: .week, now: now.addingTimeInterval(60))
    #expect(tail.totals.reduce(0) { $0 + $1.write } == 1780)
    let last = try #require(tail.totals.last)
    let writers = try await db.concurrentWriters(in: [last])
    #expect(writers.first?.bytes == 12)
    try await recorder.clear()
    #expect(try await db.diskReview(range: .week, now: now).totals.isEmpty)
}

private func diskSnapshot(_ t: Int, _ bytes: [Int], uptime: Int? = nil, processes: [RawProcessCounter] = []) -> SystemSnapshot {
    let counters = bytes.enumerated().map { i, value in
        RawDiskCounter(registryID: UInt64(i+1), name: "Test SSD", bytesRead: UInt64(value), bytesWritten: UInt64(value),
            readOperations: UInt64(value), writeOperations: UInt64(value), capacity: 1_000_000, bsdName: "disk\(i)", isPhysical: i < 2)
    }
    return SystemSnapshot(date: Date(timeIntervalSince1970: Double(hour) + Double(t)), uptime: Double(uptime ?? t),
        processes: processes, disks: counters, volumes: [], cpuUserTicks: 0, cpuSystemTicks: 0, cpuNiceTicks: 0, cpuIdleTicks: 0,
        networkInterfaces: [], cpuStatsAvailable: false, networkInterfacesAvailable: false, processNetworkAvailable: false)
}

@MainActor @Test func diskReviewBoundsLiveSamplesAndBreaksDiscontinuities() throws {
    let store = MonitorStore()
    store.setSamplingInterval(1)
    for t in 0...630 { store.ingest(diskSnapshot(t, [t, 3*t, 10*t])) }
    let frozen = store.diskReview(range: .tenMinutes)
    #expect(frozen.devices.count == 2)
    #expect(frozen.totals.count == 600)
    #expect(frozen.totals.allSatisfy { $0.write == 4 && $0.operations == 8 })
    #expect(store.diskReview(range: .live).totals.count == 60)
    let first = try #require(frozen.devices.first { $0.bsdName == "disk0" })
    let second = try #require(frozen.devices.first { $0.bsdName == "disk1" })
    store.ingest(diskSnapshot(631, [632]))
    store.ingest(diskSnapshot(632, [633, 9999]))
    store.ingest(diskSnapshot(633, [2, 10000]))
    store.ingest(diskSnapshot(700, [4000, 40000]))
    let gaps = store.diskReview(range: .tenMinutes)
    #expect(gaps.totals.last?.write == 1)
    #expect(gaps.intervals(for: second.id).last?.write == 1)
    #expect(gaps.intervals(for: first.id).last?.end == diskSnapshot(632, []).date)
    #expect(frozen.intervals(for: first.id).last?.end == diskSnapshot(630, []).date)
    store.stop()
    store.ingest(diskSnapshot(701, [8000, 80000]))
    let resumed = store.diskReview(range: .tenMinutes)
    #expect(resumed.totals.last == gaps.totals.last)
    #expect(resumed.totals.count == gaps.totals.count - 1)
    store.clearHistory()
    #expect(store.diskReview(range: .live).totals.isEmpty)
}

@Test func diskReviewDeletedDescriptorsOnRealFiles() async throws {
    let root = reviewTestRoot.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("open")
    let linked = root.appendingPathComponent("other")
    try Data(repeating: 27, count: 8192).write(to: file)
    try Data(repeating: 9, count: 4096).write(to: linked)
    try FileManager.default.linkItem(at: linked, to: root.appendingPathComponent("kept"))
    let fd = open(file.path, O_RDWR), fd2 = dup(fd), other = open(linked.path, O_RDONLY)
    defer { close(fd); close(fd2); close(other) }
    try #require(fd >= 0 && fd2 >= 0 && other >= 0)
    try #require(ftruncate(fd, 512 * 1024 * 1024) == 0 && fsync(fd) == 0)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.removeItem(at: linked)
    var st = stat(), remaining = stat()
    try #require(fstat(fd, &st) == 0 && fstat(other, &remaining) == 0)
    var usage = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    try #require(rc == 0)
    let session = ProcessSession(pid: getpid(), startAbstime: usage.ri_proc_start_abstime)
    let sampler = OpenFileSampler(budget: .init(maximumFilesPerProcess: 2048))
    let before = ContinuousClock.now
    let report = try await sampler.inspectDeletedFiles(sessions: [session])
    print("Inspect deleted FD, 1 process", ContinuousClock.now - before, "logical", st.st_size, "allocated", st.st_blocks * 512)
    let fileRows = report.files.filter { $0.id.inode == st.st_ino }
    #expect(fileRows.count == 1)
    #expect(fileRows.first?.descriptors == 2)
    #expect(fileRows.first?.logical == 512 * 1024 * 1024)
    #expect(fileRows.first?.allocated == UInt64(st.st_blocks) * 512)
    #expect(!report.files.contains { $0.id.inode == remaining.st_ino })
    let stale = ProcessSession(pid: session.pid, startAbstime: session.startAbstime + 1)
    #expect(try await sampler.inspectDeletedFiles(sessions: [stale]).state == .processEnded)
    let small = OpenFileSampler(budget: .init(maximumFilesPerProcess: 2))
    #expect(try await small.inspectDeletedFiles(sessions: [session]).budgetLimited)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try process.run()
    process.waitUntilExit()
    let ended = ProcessSession(pid: process.processIdentifier, startAbstime: session.startAbstime)
    #expect(try await sampler.inspectDeletedFiles(sessions: [ended]).state == .processEnded)
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await sampler.inspectDeletedFiles(sessions: [session])
    }
    await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
}

@MainActor @Test func diskReviewLiveDeviceCountersMatchRealSnapshots() async throws {
    guard ProcessInfo.processInfo.environment["FDK_REVIEW_LIVE"] == "1" else { return }
    let store = MonitorStore()
    let baseline = await SystemSampler.shared.collect()
    store.ingest(baseline)
    let file = reviewTestRoot.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data(repeating: 89, count: 8 * 1_048_576).write(to: file)
    let h = try FileHandle(forWritingTo: file)
    try h.synchronize()
    try h.close()
    try await Task.sleep(for: .seconds(1))
    let next = await SystemSampler.shared.collect()
    store.ingest(next)
    let observed = store.diskReview(range: .live)
    let before = Dictionary(uniqueKeysWithValues: baseline.disks.filter(\.isPhysical).map { ($0.registryID, $0) })
    let physical = next.disks.filter { $0.isPhysical && before[$0.registryID] != nil }
    try #require(!physical.isEmpty)
    #expect(observed.devices.count == physical.count)
    var total: UInt64 = 0
    for disk in physical {
        let first = try #require(before[disk.registryID])
        let device = try #require(observed.devices.first { $0.bsdName == disk.bsdName })
        let row = try #require(observed.intervals(for: device.id).first)
        #expect(row.write == disk.bytesWritten - first.bytesWritten)
        #expect(row.read == disk.bytesRead - first.bytesRead)
        if disk.hasOperationCounts && first.hasOperationCounts {
            #expect(row.readOperations == disk.readOperations - first.readOperations)
            #expect(row.writeOperations == disk.writeOperations - first.writeOperations)
            #expect(row.observedSeconds == next.uptime - baseline.uptime)
            print("Verified directional operations", disk.bsdName, row.readOperations as Any, row.writeOperations as Any)
        } else { #expect(row.operations == nil) }
        total += row.write
    }
    #expect(observed.totals.first?.write == total)
    print("Matched live device deltas", physical.count, "total observed write bytes", total)
}

@Test func diskReviewLimitsInactiveDevicesAndSnapshotSize() {
    var buffer = DiskReviewBuffer()
    let end = Date(timeIntervalSince1970: Double(hour))
    for i in 0..<34 {
        for t in -599...0 {
            let time = end.addingTimeInterval(Double(t))
            let row = DiskInterval(start: time.addingTimeInterval(-1), end: time, read: 7, write: 9)
            buffer.append(row, for: ReviewDevice(id: String(i), name: "SSD", lastSeen: time))
        }
    }
    let cutoff = end.addingTimeInterval(-600)
    var durations: [Duration] = []
    for _ in 0..<25 {
        let start = ContinuousClock.now
        let all = buffer.snapshot(since: cutoff, end: end)
        durations.append(ContinuousClock.now - start)
        #expect(all.devices.count == 32)
        #expect(all.samples.values.allSatisfy { $0.count == 600 })
    }
    durations.sort()
    print("32 x 600 snapshot n=25 p50", durations[12], "p95", durations[23], "interval stride", MemoryLayout<DiskInterval>.stride)
    #expect(buffer.snapshot(since: end, end: end.addingTimeInterval(600)).devices.isEmpty)
}

@MainActor @Test func diskReviewRejectsClockDriftAndIncludesQuietApplications() async throws {
    let store = MonitorStore()
    let processes: [RawProcessCounter] = (0..<240).map { index in
        let name = "IdleTool-\(index)"
        return RawProcessCounter(pid: Int32(1_000 + index), startAbstime: 5, name: name, path: "/usr/bin/" + name,
            cpuTimeNanoseconds: 0, bytesRead: 0, bytesWritten: 0, networkBytesReceived: nil, networkBytesSent: nil)
    }
    store.ingest(diskSnapshot(0, [100], uptime: 100, processes: processes))
    store.ingest(diskSnapshot(1, [142], uptime: 142, processes: processes))
    #expect(store.diskReview(range: .live).totals.isEmpty)
    let targets = await store.inspectionTargets(matching: "")
    #expect(targets.count == 240)
    let search = await store.inspectionTargets(matching: "idleTOOL-239")
    let idle = try #require(search.first)
    #expect(store.inspectionSessions(for: idle).map(\.pid) == [1_239])
    store.ingest(diskSnapshot(2, [149], uptime: 143))
    #expect(store.diskReview(range: .live).totals.map(\.write) == [7])
    #expect(await store.inspectionTargets(matching: "").isEmpty)
    #expect(store.inspectionSessions(for: idle) == idle.sessions)
    store.ingest(diskSnapshot(1, [170], uptime: 144))
    #expect(store.diskReview(range: .live).totals.isEmpty)
}

@Test func diskReviewReadsDenseHistoryWithoutOverlappingResolutions() async throws {
    // Model the retained tiers directly, avoiding 43,200 separate writes in a query test.
    let root = reviewTestRoot.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("review.sqlite3")
    let database = try HistoryDatabase(location: .file(url))
    let upper = hour + 18 * 3600
    let now = Date(timeIntervalSince1970: Double(upper))
    for (width, count) in [(60, 1440), (900, 672), (3600, 720)] {
        _ = try reviewSQL(url, """
            WITH RECURSIVE ticks(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM ticks WHERE i<\(count))
            INSERT INTO system_bucket SELECT \(upper)-i*\(width),\(width),\(width),\(width),\(width),2*\(width),0,0,NULL,0,0,0 FROM ticks
            """)
    }
    for disk in ["one", "two"] {
        _ = try reviewSQL(url, """
            INSERT INTO device_bucket SELECT start_epoch,resolution_seconds,'\(disk)','SSD',resolution_seconds/2,resolution_seconds FROM system_bucket
            """)
    }
    for period in [DiskReviewRange.today, .week, .month] {
        var durations: [Duration] = []
        for _ in 0..<10 {
            let start = ContinuousClock.now
            let data = try await database.diskReview(range: period, now: now)
            durations.append(ContinuousClock.now - start)
            let elapsed = UInt64(now.timeIntervalSince(period.start(endingAt: now)))
            // On a half-hour time zone the partial first hour is older than the fine tiers.
            let expected = period == .month ? elapsed / 3600 * 3600 : elapsed
            #expect(data.totals.reduce(0) { $0 + $1.write } == 2 * expected)
            #expect(data.intervals(for: "one").reduce(0) { $0 + $1.write } == expected)
            #expect(data.unresolved == 0)
        }
        durations.sort()
        print("Dense review", period, "two devices n=10 median", (durations[4] + durations[5]) / 2, "max", durations[9])
    }
}

private func insightInterval(_ start: Date, _ width: Double, _ writes: UInt64, reads: UInt64 = 0,
                             seconds: Double? = nil, balanced: Bool = true) -> DiskInterval {
    DiskInterval(start: start, end: start.addingTimeInterval(width), read: reads, write: writes,
                 observedSeconds: seconds ?? width, reconciled: balanced)
}

@Test func diskReviewHighlightsFilterCoverageAndPreserveExactIndices() throws {
    let base = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(hour)))
    let rows = (0..<20).map { (i: Int) -> DiskInterval in
        insightInterval(base.addingTimeInterval(Double(i * 60)), 60, i == 4 ? 10 : 1,
                        reads: i == 15 ? 30 : 0, seconds: i == 6 ? 56 : 60, balanced: i != 11)
    }
    let report = DiskReview(devices: [], totals: rows, samples: [:], end: rows.last!.end)
    let writes = try report.highlights(for: nil, range: .today, ranking: .writes)
    #expect(writes.qualified == 18 && writes.expected == 20)
    #expect(writes.rows.map(\.span) == [0...4, 12...16])
    #expect(writes.rows.first?.share == 14.0 / 27.0)
    let reads = try report.highlights(for: nil, range: .today, ranking: .reads)
    #expect(reads.rows.map(\.span) == [12...16])
    #expect(try report.highlights(for: "missing", range: .today, ranking: .reads).rows.isEmpty)
    for s in [0.0, 56.999, 63.001, 64] { #expect(!insightInterval(base, 60, 0, seconds: s).qualifies) }
    for s in [57.0, 63] { #expect(insightInterval(base, 60, 0, seconds: s).qualifies) }
}

@Test func diskReviewHighlightsJoinFineCellsWithoutBridgingHoles() throws {
    let base = Date(timeIntervalSince1970: Double(hour))
    let first = (0..<15).map { insightInterval(base.addingTimeInterval(Double($0 * 60)), 60, 1) }
    let rest = (1...3).map { insightInterval(base.addingTimeInterval(Double($0 * 900)), 900, 15) }
    let all = first + rest
    let devices = ["1", "2"].map { ReviewDevice(id: $0, name: "Same", lastSeen: all.last!.end) }
    let partial = Array(all.dropFirst())
    let data = DiskReview(devices: devices, totals: all, samples: ["1": all, "2": partial], end: all.last!.end)
    let result = try data.highlights(for: "1", range: .week, ranking: .writes)
    #expect(result.rows.map(\.span) == [0...17])
    #expect(result.rows.first?.bytes == 60)
    #expect(try data.highlights(for: "2", range: .week, ranking: .writes).rows.isEmpty)
    #expect(try data.highlights(for: "1", range: .month, ranking: .writes).rows.first?.bytes == 60)
    let comparison = try data.compare(all[...], historical: true)
    #expect(comparison.map(\.write) == [60, nil])
    #expect(try data.compare([all[0], all[2]][...], historical: true).allSatisfy { $0.read == nil })
}

@Test func diskReviewSustainedWritesRequireContinuousRuns() throws {
    let base = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(hour)))
    func result(_ values: [UInt64]) throws -> DiskHighlights {
        let rows = values.enumerated().map { insightInterval(base.addingTimeInterval(Double($0.offset * 60)), 60, $0.element) }
        return try DiskReview(devices: [], totals: rows, samples: [:], end: rows.last!.end)
            .highlights(for: nil, range: .today, ranking: .sustainedWrites)
    }
    #expect(try result(Array(repeating: 0, count: 30)).rows.isEmpty)
    #expect(try result(Array(repeating: 10, count: 7)).rows.isEmpty)
    let high = try result([0, 1, 1, 1, 1, 5, 5, 5, 0, 5, 5, 5, 6, 0, 70])
    #expect(high.threshold == 5)
    #expect(high.rows.map(\.span) == [9...12, 5...7])
    #expect(high.rows.map(\.bytes) == [21, 15])
}

@Test func diskReviewRankingSQLiteCoverageAndBenchmark() async throws {
    let root = reviewTestRoot.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("highlights.sqlite3")
    let database = try HistoryDatabase(location: .file(file))
    let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(hour)))
    let epoch = Int64(day.timeIntervalSince1970)
    _ = try reviewSQL(file, """
        WITH RECURSIVE ticks(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM ticks WHERE i<1199)
        INSERT INTO system_bucket SELECT \(epoch)+i*60,60,60,CASE WHEN i=10 THEN 12 ELSE 60 END,60,120,0,0,NULL,0,0,0 FROM ticks
        """)
    _ = try reviewSQL(file, "INSERT INTO device_bucket SELECT start_epoch,60,'a','SSD',60,120 FROM system_bucket WHERE start_epoch!=\(epoch+6000)")
    let data = try await database.diskReview(range: .today, now: day.addingTimeInterval(72_000))
    #expect(data.unresolved == 1 && data.totals.count == 1200)
    var times = [Duration]()
    for _ in 0..<100 {
        let now = ContinuousClock.now
        let result = try data.highlights(for: nil, range: .today, ranking: .writes)
        times.append(ContinuousClock.now - now)
        #expect(result.qualified == 1198 && result.rows.count == 5)
        #expect(result.rows.map(\.span) == [0...4,5...9,11...15,16...20,21...25])
    }
    print("1200 cells, 100 rankings, p95", times.sorted()[94])
}

@Test func diskReviewSpaceBoundariesAndIndependentAPFSCounters() throws {
    let base = Date(timeIntervalSince1970: Double(hour))
    var buffer = SpaceBuffer()
    func record(_ t: Int, _ free: Int64, _ blocks: Int64?, _ meta: Int64?, mount: UInt64 = 4) {
        let date = base.addingTimeInterval(Double(t))
        let row = insightInterval(date.addingTimeInterval(-1), 1, 100)
        let item = VolumeSample(identity: .init(driver: 1, media: 2, mount: mount), name: "Data", bsdName: "x",
                                isAPFS: true, available: free, blockWrites: blocks, metadataWrites: meta)
        buffer.record([item], at: date, devices: [1: ("device", row)])
    }
    record(0, 100, 2, 1); record(1, 130, 2, 2); record(2, 40, 4, 4); record(3, 85, 22, 8)
    let rows = try #require(buffer.snapshot(since: base).first)
    let summary = try #require(rows.summary(from: base, to: base.addingTimeInterval(3)))
    #expect(summary.change == -15 && summary.drawdown == 90 && summary.recovery == 45)
    #expect(summary.blockWrites == 20 && summary.metadataWrites == 7)
    record(4, 95, 0, 9); record(5, 85, nil, 10)
    let reset = try #require(buffer.snapshot(since: base).first?.summary(from: base, to: base.addingTimeInterval(5)))
    #expect(reset.blockWrites == nil && reset.metadataWrites == 9)
    buffer.interrupt(); record(6, 90, 5, 10); record(7, 90, 5, 10)
    #expect(buffer.snapshot(since: base).first?.summary(from: base, to: base.addingTimeInterval(7)) == nil)
    record(8, 75, 6, 11, mount: 5); record(9, 80, 6, 11, mount: 5)
    #expect(buffer.snapshot(since: base).map(\.rows.count).sorted() == [1, 6])
    for i in 10...650 { record(i, 10, 10, 10, mount: 5) }
    let latest = buffer.snapshot(since: base)
    #expect(latest.count == 1 && latest.first?.rows.count == 600)
    #expect(latest.first?.rows.first?.disk.start == base.addingTimeInterval(50))
}

@MainActor @Test func diskReviewNativeVolumeActivity() async throws {
    guard ProcessInfo.processInfo.environment["FDK_REVIEW_LIVE"] == "1" else { return }
    let id = UUID(), store = MonitorStore()
    store.observeSpace(id, enabled: true)
    let sampler = SystemSampler.shared
    let before = await sampler.collect(includeSpace: true)
    store.ingest(before)
    let path = reviewTestRoot.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    try Data(repeating: 43, count: 8 * 1024 * 1024).write(to: path)
    let fd = try FileHandle(forWritingTo: path)
    try fd.synchronize()
    var mount = statfs()
    try #require(fstatfs(fd.fileDescriptor, &mount) == 0)
    let source = withUnsafeBytes(of: &mount.f_mntfromname) { bytes in
        String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    try fd.close()
    try await Task.sleep(for: .seconds(1))
    let after = await sampler.collect(includeSpace: true)
    store.ingest(after)
    let review = store.diskReview(range: .tenMinutes, includeSpace: true)
    try #require(review.volumes.contains { "/dev/" + $0.bsdName == source })
    print("Verified volume of test file", source)
    for series in review.volumes {
        let volume = try #require(after.volumeSamples.first { $0.identity == series.id })
        let previous = try #require(before.volumeSamples.first { $0.identity == series.id })
        let physical = try #require(after.disks.first { $0.registryID == volume.identity.driver && $0.isPhysical })
        #expect(review.devices.contains { $0.id == series.device && $0.bsdName == physical.bsdName })
        let data = try #require(series.summary(from: before.date, to: after.date))
        #expect(data.change == volume.available - previous.available)
        if let a = previous.blockWrites, let b = volume.blockWrites, b >= a { #expect(data.blockWrites == UInt64(b - a)) }
        if let a = previous.metadataWrites, let b = volume.metadataWrites, b >= a { #expect(data.metadataWrites == UInt64(b - a)) }
        print("Volume mapping", volume.bsdName, physical.bsdName, "change", data.change, "APFS block delta", data.blockWrites as Any)
    }
    store.observeSpace(id, enabled: false)
    let idle = await sampler.collect()
    #expect(idle.volumeSamples.isEmpty)
    store.ingest(idle)
    #expect(store.diskReview(range: .tenMinutes, includeSpace: true).volumes.allSatisfy { $0.rows.count == 1 })
    store.clearHistory()
    #expect(store.diskReview(range: .tenMinutes, includeSpace: true).volumes.isEmpty)
}

@MainActor @Test func diskReviewOperationsRejectUnavailableAndResetCounters() throws {
    let store = MonitorStore()
    func sample(_ t: Int, _ operations: UInt64, available: Bool = true) {
        let base = diskSnapshot(t, [t, 2*t, 500*t])
        let first = RawDiskCounter(registryID: 1, name: "SSD", bytesRead: UInt64(20*t), bytesWritten: UInt64(80*t),
            readOperations: UInt64(3*t), writeOperations: operations, capacity: 10_000, bsdName: "disk0", isPhysical: true,
            hasOperationCounts: available)
        store.ingest(SystemSnapshot(date: base.date, uptime: base.uptime, processes: [], disks: [first] + base.disks.dropFirst(),
            volumes: [], cpuUserTicks: 0, cpuSystemTicks: 0, cpuNiceTicks: 0, cpuIdleTicks: 0, networkInterfaces: [],
            cpuStatsAvailable: false, networkInterfacesAvailable: false, processNetworkAvailable: false))
    }
    sample(0, 11); sample(1, 13); sample(2, 1); sample(3, 8); sample(4, 8, available: false); sample(5, 8); sample(6, 8)
    let report = store.diskReview(range: .tenMinutes)
    let first = try #require(report.devices.first { $0.bsdName == "disk0" })
    let rows = report.intervals(for: first.id)
    #expect(rows.map(\.writeOperations) == [2, nil, 7, nil, nil, 0])
    #expect(rows.allSatisfy { $0.write == 80 })
    #expect(report.totals.map(\.operations) == [9, nil, 14, nil, nil, 7])
    #expect(report.totals.last?.readOperations == 5 && report.totals.last?.writeOperations == 2)
}

@Test func diskReviewSpaceExpiresByTimeWhileIdle() throws {
    let base = Date(timeIntervalSince1970: Double(hour))
    var buffer = SpaceBuffer()
    for i in 0...740 {
        let end = base.addingTimeInterval(Double(i * 3))
        let row = insightInterval(end.addingTimeInterval(-3), 3, 15)
        let item = VolumeSample(identity: .init(driver: 1, media: 2, mount: 3), name: "Data", bsdName: "disk",
                                isAPFS: true, available: Int64(5000 - i), blockWrites: nil, metadataWrites: nil)
        buffer.record([item], at: end, devices: [1: ("a", row)])
    }
    let frozen = try #require(buffer.snapshot(since: .distantPast).first)
    #expect(frozen.rows.count == 200 && frozen.rows.first?.before == 4460)
    buffer.interrupt()
    buffer.expire(at: base.addingTimeInterval(2820))
    #expect(buffer.snapshot(since: .distantPast).isEmpty)
    #expect(frozen.rows.last?.after == 4260)
}
