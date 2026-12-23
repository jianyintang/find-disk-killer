import Foundation

@Test func diskTraceWideOutputTruncatedAbsoluteSuffixDoesNotBecomeRootPath() {
    let prefix = "12:34:56.123456  " + "getattrlist".padding(toLength:17,withPad:" ",startingAt:0) + String(repeating:" ",count:21)
    let suffix = "/redeven/internal/" + String(repeating:"x",count:221-prefix.utf8.count-3-17)
    let line = prefix + suffix + "   0.000001 tool.42"
    guard case .event(let event) = VolumeAccessTraceParser.parse(line:line,on:Date()) else {
        Issue.record("Expected parsed width-limited event"); return
    }
    #expect(event.path == nil)
    #expect(event.pathWasTruncated)
    let complete = prefix + "/Users/test/file" + String(repeating:" ",count:80) + "0.000001 tool.42"
    guard case .event(let known) = VolumeAccessTraceParser.parse(line:complete,on:Date()) else {
        Issue.record("Expected complete path"); return
    }
    #expect(known.path == "/Users/test/file")
    #expect(!known.pathWasTruncated)
}
import Testing
@testable import FindDiskKillerCore

private func traceDB() throws -> (DiskTraceRepository,URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdk-tests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    return (try DiskTraceRepository(url:directory.appendingPathComponent("trace.sqlite")),directory)
}
private func traceEvent(_ index:Int,bytes:UInt64? = 100,layer:String = "request",attribution:String = "target") -> DiskTraceEvent {
    DiskTraceEvent(timestamp:Date(timeIntervalSince1970:1_800_000_000 + Double(index%60)),operation:layer == "request" ? "write" : "wrdata",layer:layer,direction:"write",bytes:bytes,path:"/Users/test/Work/\(index%5)/file\(index%11)",device:nil,process:DiskTraceProcess(id:"\(index):1",name:"process\(index)",pid:Int32(index+1),startAbstime:1),attribution:attribution)
}

@Test func diskTraceSeparatesDeviceAndFileFields() throws {
    let day = Date()
    guard case .event(let event) = VolumeAccessTraceParser.parse(line:"12:34:56.250000 WrData D=0x0000 B=0x1000 /dev/NOTFOUND /dev/null 0.000120 Tool.9988",on:day) else { Issue.record("event missing");return }
    #expect(event.isDeviceIO)
    #expect(event.devicePath == "/dev/NOTFOUND")
    #expect(event.path == "/dev/null")
    #expect(event.requestedBytes == 4_096)
    guard case .event(let spaced) = VolumeAccessTraceParser.parse(line:"12:34:56.250000 RdData D=0x0000 B=0x1000 /dev/disk3 /Users/test/My Project/file.db 0.000120 Tool.9988",on:day) else { Issue.record("event missing");return }
    #expect(spaced.path == "/Users/test/My Project/file.db")
    #expect(spaced.devicePath == "/dev/disk3")
    #expect(!VolumeAccessTraceTarget(volumeID:"root",name:"root",mountPath:"/").contains(path:"/dev/null"))
}

@Test func diskTraceMountAttributionUsesMostSpecificMount() {
    let root = DiskTraceMount(id:"root",name:"root",path:"/",device:"disk3s1",physicalDevices:["disk0"])
    let data = DiskTraceMount(id:"data",name:"data",path:"/System/Volumes/Data",device:"disk3s5",physicalDevices:["disk0"])
    let external = DiskTraceMount(id:"external",name:"external",path:"/Volumes/External",device:"disk7s1",physicalDevices:["disk6"])
    let target = DiskTraceTarget(id:"root",name:"root",kind:.volume,mounts:[root,data],allMounts:[root,data,external],physicalDevices:["disk0"])
    #expect(target.contains(path:"/Users/test/db"))
    #expect(target.contains(path:"/System/Volumes/Data/Users/test/db"))
    #expect(!target.contains(path:"/Volumes/External/db"))
    #expect(!target.contains(path:"/dev/null"))
    #expect(!target.contains(device:"/dev/NOTFOUND"))
    #expect(target.contains(device:"/dev/disk3s5"))
}

@Test func diskTraceCanonicalPathsAreLexicalAndKeepOnePrivateAlias() {
    for path in ["/var/folders/test/file","/private/var/folders/test/file","/System/Volumes/Data/private/var/folders/test/file"] {
        #expect(DiskTraceTarget.canonicalPath(path) == "/private/var/folders/test/file")
    }
    #expect(DiskTraceTarget.canonicalPath("/tmp/folder/../file") == "/private/tmp/file")
    #expect(DiskTraceTarget.canonicalPath("/Users/test/./My  Project//file") == "/Users/test/My  Project/file")
    #expect(DiskTraceTarget.canonicalPath("/../../file") == "/file")
}

@Test func diskTraceKeepsAllEventsAndProcessIdentitiesBeyondOldCaps() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    try await repo.append((0..<1_200).map { traceEvent($0) })
    let totals = try await repo.totals(DiskTraceQuery())
    #expect(totals.events == 1_200)
    #expect(totals.processCount == 1_200)
    #expect(totals.writeBytes == 120_000)
    var q = DiskTraceQuery();q.page = 11
    #expect(try await repo.events(q).count == 100)
    let ranks = try await repo.ranks(.directory,query:DiskTraceQuery(),direct:true)
    #expect(ranks.reduce(UInt64(0)) { $0 + $1.writeBytes } == totals.writeBytes)
    let roots = try await repo.ranks(.directory,query:DiskTraceQuery(),parent:"")
    #expect(roots.count == 1)
    #expect(roots.first?.writeBytes == totals.writeBytes)
}

@Test func diskTraceFiltersAndLayersKeepTotalsConsistent() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    try await repo.append((0..<100).map { traceEvent($0) })
    try await repo.append([traceEvent(100,bytes:5_000,layer:"device"),traceEvent(101,bytes:999,attribution:"unknownDevice"),traceEvent(102,bytes:nil)])
    var query = DiskTraceQuery()
    let totals = try await repo.totals(query)
    #expect(totals.writeBytes == 10_000)
    #expect(totals.events == 101)
    #expect(totals.unknownBytes == 1)
    query.directory = "/Users/test/Work/2";query.start = Date(timeIntervalSince1970:1_800_000_010);query.end = Date(timeIntervalSince1970:1_800_000_030)
    let filtered = try await repo.totals(query)
    let ranks = try await repo.ranks(.process,query:query)
    #expect(ranks.reduce(UInt64(0)) { $0 + $1.writeBytes } == filtered.writeBytes)
    #expect(try await repo.events(query).count == Int(filtered.events))
    query = DiskTraceQuery();query.layer = "device"
    #expect(try await repo.totals(query).writeBytes == 5_000)
    let quality = try await repo.qualities()
    #expect(quality.contains { $0.reason == "unknownDevice" && $0.count == 1 })
    #expect(quality.contains { $0.reason == "unknownBytes" && $0.count == 1 })
}

@Test func diskTraceSnapshotIsConsistentAndReopenable() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    try await repo.append([traceEvent(1)])
    let copy = directory.appendingPathComponent("copy.sqlite")
    try await repo.snapshot(to:copy)
    try await repo.append([traceEvent(2)])
    let reopened = try DiskTraceRepository(url:copy)
    #expect(try await reopened.totals(DiskTraceQuery()).events == 1)
    #expect(try await repo.totals(DiskTraceQuery()).events == 2)
}

@Test func diskTraceBatchedQualityPreservesCountsAndOutOfOrderTimeBounds() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    var events = [traceEvent(9,bytes:nil,attribution:"unknownPath"),traceEvent(2,bytes:nil,attribution:"unknownPath")]
    for index in events.indices { events[index].process.pid = nil;events[index].succeeded = false }
    try await repo.append(events)
    try await repo.append([events[0]])
    let quality = try await repo.qualities()
    for reason in ["unknownPath","unknownBytes","unknownProcess","failed"] {
        let value = try #require(quality.first { $0.reason == reason })
        #expect(value.count == 3)
        #expect(value.first == events[1].timestamp)
        #expect(value.last == events[0].timestamp)
    }
    var query = DiskTraceQuery();query.includeDiagnostics = true
    #expect(try await repo.events(query).count == 3)
    #expect(try await repo.totals(DiskTraceQuery()).events == 0)
}

@Test func diskTraceMillionEventReplayRetainsEveryRow() async throws {
    guard ProcessInfo.processInfo.environment["FDK_TRACE_MILLION_TEST"] == "1" else { return }
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    let start = ContinuousClock.now
    for batch in 0..<1_000 {
        try await repo.append((0..<1_000).map { value in
            var event = traceEvent(value)
            event.timestamp = Date(timeIntervalSince1970:1_800_000_000 + Double(batch))
            return event
        })
    }
    let queryStart = ContinuousClock.now
    let totals = try await repo.totals(DiskTraceQuery())
    let ranks = try await repo.ranks(.process,query:DiskTraceQuery())
    let points = try await repo.points(DiskTraceQuery())
    #expect(totals.events == 1_000_000)
    #expect(totals.writeBytes == 100_000_000)
    #expect(ranks.count == 100)
    #expect(points.count == 1_000)
    for dimension in ["totals","processes","files","directories","timeline","filtered"] {
        var times: [Double] = []
        for _ in 0..<7 {
            let began = ContinuousClock.now
            switch dimension {
            case "totals": _ = try await repo.totals(DiskTraceQuery())
            case "processes": _ = try await repo.ranks(.process,query:DiskTraceQuery())
            case "files": _ = try await repo.ranks(.file,query:DiskTraceQuery())
            case "directories": _ = try await repo.ranks(.directory,query:DiskTraceQuery(),direct:true)
            case "timeline": _ = try await repo.points(DiskTraceQuery())
            default:
                var query = DiskTraceQuery();query.start = Date(timeIntervalSince1970:1_800_000_490);query.end = Date(timeIntervalSince1970:1_800_000_510)
                _ = try await repo.ranks(.process,query:query)
            }
            let elapsed = began.duration(to:.now).components
            times.append(Double(elapsed.seconds)*1000+Double(elapsed.attoseconds)/1e15)
        }
        print("FDK_TRACE_PERF \(dimension) p95_ms=\(times.sorted().last!)")
    }
    print("Disk trace million replay: \(start.duration(to:.now)); analysis: \(queryStart.duration(to:.now))")
}

@Test func diskTracePhysicalIntervalsUseObservedDuration() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    try await repo.appendDeviceSample(time:Date(timeIntervalSince1970:102),duration:2,read:400,write:800,device:"disk0")
    let points = try await repo.devicePoints()
    #expect(points.map(\.second) == [100,101])
    #expect(points.allSatisfy { $0.readBytes == 200 && $0.writeBytes == 400 })
    var query = DiskTraceQuery(); query.start = Date(timeIntervalSince1970:101); query.end = Date(timeIntervalSince1970:102)
    #expect(try await repo.devicePoints(query).map(\.writeBytes) == [400])
}

@Test func diskTraceDirectoryDirectAndSubtreeMetricsDoNotOverlap() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    var direct = traceEvent(1); direct.path = "/Work/one.db"
    var nested = traceEvent(2); nested.path = "/Work/child/two.db"; nested.bytes = 300
    try await repo.append([direct,nested])
    let rows = try await repo.ranks(.directory,query:DiskTraceQuery(),parent:"/")
    let work = try #require(rows.first)
    #expect(work.writeBytes == 400)
    #expect(work.directWriteBytes == 100)
    let flat = try await repo.ranks(.directory,query:DiskTraceQuery(),direct:true)
    #expect(flat.reduce(UInt64(0)) { $0 + $1.writeBytes } == 400)
}

@Test func diskTracePIDReuseKeepsDistinctSourcesAndFailuresExcludeBytes() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    var first = traceEvent(1); first.process = .init(id:"99:1",name:"Tool",pid:99,startAbstime:1)
    var reused = first; reused.process = .init(id:"99:2",name:"Tool",pid:99,startAbstime:2)
    var failed = first; failed.bytes = 9_999; failed.succeeded = false
    try await repo.append([first,reused,failed])
    let total = try await repo.totals(DiskTraceQuery())
    #expect(total.processCount == 2 && total.writeBytes == 200)
    #expect(try await repo.ranks(.process,query:DiskTraceQuery()).count == 2)
    #expect(try await repo.qualities().contains { $0.reason == "failed" })
}

@Test func diskTraceReadOnlyRejectsInvalidDatabaseAndMutation() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    try await repo.append([traceEvent(1)])
    let url = directory.appendingPathComponent("snapshot.sqlite")
    try await repo.snapshot(to:url)
    let reopened = try DiskTraceRepository(url:url,readOnly:true)
    await #expect(throws:(any Error).self) { try await reopened.append([traceEvent(2)]) }
    #expect(try await reopened.totals(DiskTraceQuery()).events == 1)
    let invalid = directory.appendingPathComponent("invalid.sqlite")
    try Data("not a database".utf8).write(to:invalid)
    #expect(throws:(any Error).self) { try DiskTraceRepository(url:invalid,readOnly:true) }
}


@Test func diskTraceUnsignedBytesRemainExactBeyondSignedSQLiteInteger() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    let bytes = UInt64(Int64.max) + 100
    try await repo.append([traceEvent(1,bytes:bytes)])
    #expect(try await repo.totals(DiskTraceQuery()).writeBytes == bytes)
    #expect(try await repo.events(DiskTraceQuery()).first?.bytes == bytes)
    #expect(try await repo.ranks(.file,query:DiskTraceQuery()).first?.writeBytes == bytes)
}

@Test func diskTraceResourceBudgetsStopWithoutDeletingEvidence() async throws {
    for mode in 0..<3 {
        let (repo,directory) = try traceDB()
        defer { try? FileManager.default.removeItem(at:directory) }
        try await repo.append([traceEvent(1)])
        await #expect(throws:DiskTraceError.self) {
            try await repo.checkStorageBudget(root:directory,availableCapacity:mode == 0 ? 0 : Int64.max,
                sessionLimit:mode == 1 ? 0 : Int64.max,totalLimit:mode == 2 ? 0 : Int64.max)
        }
        #expect(try await repo.totals(DiskTraceQuery()).events == 1)
    }
}

@Test func diskTraceParserPreservesFilenameTokensAndSpacing() throws {
    let path = "/Users/test/My  Project/(draft) W B=999 [2] /dev/null.db"
    let line = "12:34:56.250000 RdData D=0 B=4096 /dev/disk3s5 \(path) 0.000120 Tool.9988"
    guard case .event(let event) = VolumeAccessTraceParser.parse(line:line,on:Date()) else {
        Issue.record("Expected event"); return
    }
    #expect(event.path == path)
    #expect(event.devicePath == "/dev/disk3s5")
    #expect(event.requestedBytes == 4096)
    #expect(event.succeeded)
    guard case .event(let ordinary) = VolumeAccessTraceParser.parse(
        line:"12:34:56.250000 write F=5 B=8 /Users/test/file /dev/not-a-device 0.000120 Tool.9988",on:Date()) else {
        Issue.record("Expected event"); return
    }
    #expect(ordinary.devicePath == nil)
    #expect(ordinary.path == "/Users/test/file /dev/not-a-device")
}

@Test func diskTraceConfirmedAPFSAliasesDoNotWidenVolumeScope() {
    let system = DiskTraceMount(id:"system",name:"System",path:"/",device:"disk3s1s1",
        physicalDevices:["disk0"],deviceAliases:["disk3s1"],containerDevice:"disk3")
    let volume = DiskTraceTarget(id:"system",name:"System",kind:.volume,mounts:[system],allMounts:[system],physicalDevices:["disk0"])
    #expect(volume.contains(device:"/dev/disk3s1"))
    #expect(!volume.contains(device:"/dev/disk3"))
    #expect(!volume.contains(device:"/dev/disk0"))
    var physical = volume; physical.kind = .physicalDisk
    #expect(physical.contains(device:"/dev/disk3"))
    #expect(physical.contains(device:"/dev/disk0"))
}

@Test func diskTraceLiveAnalysisUsesOneConsistentSnapshot() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    let writer = Task {
        for _ in 0..<40 {
            try await repo.append((0..<20).map { traceEvent($0) })
            await Task.yield()
        }
    }
    for _ in 0..<30 {
        var request = DiskTraceAnalysisRequest(query:DiskTraceQuery())
        request.dimension = .process; request.includeDetails = true; request.includeOverview = true
        let result = try await repo.analysis(request)
        #expect(result.rows.reduce(UInt64(0)) { $0 + $1.writeBytes } == result.totals.writeBytes)
        #expect(result.detailFiles.reduce(UInt64(0)) { $0 + $1.writeBytes } == result.totals.writeBytes)
        #expect(result.detailDirectories.reduce(UInt64(0)) { $0 + $1.writeBytes } == result.totals.writeBytes)
        #expect(result.points.reduce(UInt64(0)) { $0 + $1.writeBytes } == result.totals.writeBytes)
    }
    try await writer.value
    #expect(try await repo.totals(DiskTraceQuery()).events == 800)
}

@Test func diskTraceDiagnosticsRemainSeparateFromRankedTotals() async throws {
    let (repo,directory) = try traceDB()
    defer { try? FileManager.default.removeItem(at:directory) }
    var failed = traceEvent(0,bytes:999);failed.succeeded = false
    try await repo.append([traceEvent(1),traceEvent(2,layer:"device",attribution:"unknownDevice"),failed])
    var query = DiskTraceQuery(); query.layer = "all";query.includeDiagnostics = true
    query.diagnosticReason = "unknownDevice"
    #expect(try await repo.events(query).count == 1)
    query.diagnosticReason = "failed"
    #expect(try await repo.events(query).first?.succeeded == false)
    #expect(try await repo.totals(DiskTraceQuery()).writeBytes == 100)
    var request = DiskTraceAnalysisRequest(query:query)
    request.dimension = .process;request.includeEvents = true;request.includeOverview = true
    let analysis = try await repo.analysis(request)
    #expect(analysis.events.count == 1)
    #expect(analysis.totals.writeBytes == 0 && analysis.rows.isEmpty && analysis.points.isEmpty)
    #expect(analysis.writeProcesses.isEmpty)
}

@Test func diskTraceDescriptorChangesPreserveNamesAndIgnoreFailedCalls() {
    let path = "/Users/test/My  Project/(draft) W B=999"
    #expect(FileAccessTraceDescriptorParser.parse(line:"12:34:56.250000 open F=5 (RW____) \(path) 0.000120 Tool.9988") == .opened(fileDescriptor:5,path:path))
    #expect(FileAccessTraceDescriptorParser.parse(line:"12:34:56.250000 open F=5 [2] /bad/path 0.000120 Tool.9988") == nil)
    #expect(FileAccessTraceDescriptorParser.parse(line:"12:34:56.250000 close F=5 [9] 0.000120 Tool.9988") == nil)
}

@Test func diskTraceParserKeepsStandaloneMetadataErrnoAndFailedDescriptor() throws {
    for detail in ["stat [  2] /Users/test/missing","read F=3[  9] /Users/test/file","WrData D=0 [  5]"] {
        let line = "12:34:56.250000 " + detail + " 0.000120 Tool.9988"
        #expect(VolumeAccessTraceParser.parse(line:line,on:Date()) == .failedCall)
        guard case .event(let event) = VolumeAccessTraceParser.parse(line:line,on:Date(),includeFailedCalls:true) else {
            Issue.record("Expected failed evidence");continue
        }
        #expect(!event.succeeded)
        if event.operation == "read" { #expect(event.fileDescriptor == 3) }
    }
}

@Test func diskTraceSystemDataMountTieUsesExplicitPathEvidence() {
    let root = DiskTraceMount(id:"root",name:"System",path:"/",device:"disk3s1",physicalDevices:["disk0"])
    let data = DiskTraceMount(id:"data",name:"Data",path:"/System/Volumes/Data",device:"disk3s5",physicalDevices:["disk0"])
    let target = DiskTraceTarget(id:"root",name:"System",kind:.volume,mounts:[root],allMounts:[root,data],physicalDevices:["disk0"])
    #expect(target.mount(for:"/usr/bin/tool")?.id == "root")
    #expect(target.mount(for:"/System/Volumes/Data/Users/test/a")?.id == "data")
    #expect(!target.contains(path:"/dev/../dev/null"))
}
