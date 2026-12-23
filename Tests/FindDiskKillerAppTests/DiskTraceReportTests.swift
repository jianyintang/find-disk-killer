import Foundation
import Testing
import PDFKit
import AppKit
import SwiftUI
@testable import FindDiskKillerCore
import FindDiskKillerTraceProtocol
@testable import FindDiskKillerApp

@Test func diskTraceCaptureReplayMeasuresFullIngestion() async throws {
    guard ProcessInfo.processInfo.environment["FDK_TRACE_CAPTURE_PERF"] == "1" else { return }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-ingestion-test-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let repo = try DiskTraceRepository(url:directory.appendingPathComponent("trace.sqlite"))
    let root = DiskTraceMount(id:"root",name:"root",path:"/",device:"disk3s1",physicalDevices:["disk0"])
    let otherMounts = (0..<20).map { DiskTraceMount(id:"external-\($0)",name:"External",path:"/Volumes/External-\($0)",device:"disk\($0+5)s1",physicalDevices:[]) }
    let target = DiskTraceTarget(id:"root",name:"root",kind:.volume,mounts:[root],allMounts:[root]+otherMounts,physicalDevices:["disk0"])
    let now = Date()
    let capture = DiskTraceCapture(repository:repo,target:target,startedAt:now.addingTimeInterval(-86_400))
    let records = (0..<20_000).map { index in
        TraceHelperRecord(line:"12:34:56.250000 write F=3 B=4096 /Users/test/Library/Application Support/Project/group-\(index%100)/file-\(index%1000).sqlite-wal 0.000120 Tool.\(index%100+1000)",process:nil)
    }
    let start = ContinuousClock.now
    for record in records { _ = VolumeAccessTraceParser.parse(line:record.line,on:now,includeFailedCalls:true) }
    print("FDK_TRACE_CAPTURE_PERF parse_20000=\(start.duration(to:.now))")
    let ingestion = ContinuousClock.now
    for offset in stride(from:0,to:records.count,by:1000) {
        try await capture.consume(.init(records:Array(records[offset..<min(offset+1000,records.count)]),droppedRecordCount:0,isFinished:false,exitCode:nil),at:now)
    }
    print("FDK_TRACE_CAPTURE_PERF ingest_20000=\(ingestion.duration(to:.now))")
    let totals = try await repo.totals(DiskTraceQuery())
    #expect(totals.events == 20_000)
    #expect(totals.writeBytes == 81_920_000)
    #expect(totals.fileCount == 1_000)
    let unknown = (0..<20_000).map { _ in
        TraceHelperRecord(line:"12:34:57.250000 pread F=9999 B=4096 0.000120 Tool.1000",process:TraceHelperProcessIdentity(pid:Int32(ProcessInfo.processInfo.processIdentifier),startAbstime:1,displayName:"Tool"))
    }
    let unknownStart = ContinuousClock.now
    for offset in stride(from:0,to:unknown.count,by:1000) {
        try await capture.consume(.init(records:Array(unknown[offset..<offset+1000]),droppedRecordCount:0,isFinished:false,exitCode:nil),at:now)
    }
    print("FDK_TRACE_CAPTURE_PERF unknown_20000=\(unknownStart.duration(to:.now))")
    #expect(try await repo.qualities().first { $0.reason == "unknownPath" }?.count == 20_000)
    #expect(try await repo.totals(DiskTraceQuery()).events == 20_000)
}

@Test func diskTraceCSVRedactsHomeAndEscapesUntrustedCells() {
    #expect(DiskTraceExporter.redactedPath("/Users/alice/Work/file",fullPaths:false) == "/Users/~/Work/file")
    #expect(DiskTraceExporter.redactedPath("/Users/alice/Work/file",fullPaths:true) == "/Users/alice/Work/file")
    #expect(DiskTraceExporter.csvField("=SUM(1,2)") == "\"'=SUM(1,2)\"")
    #expect(DiskTraceExporter.csvField("hello,\"world\"") == "\"hello,\"\"world\"\"\"")
}

@Test func diskTracePDFPaginatesLongReports() throws {
    let text = (0..<500).map { "\($0) /Users/~/Project/file-\($0).db — Read 20 MB Write 30 MB" }.joined(separator:"\n")
    let data = try DiskTraceExporter.pdfData(text:text)
    let document = try #require(PDFDocument(data:data))
    #expect(document.pageCount > 1)
    #expect(document.string?.contains("file-499.db") == true)
}

@Test func diskTraceCaptureExcludesNullAndDoesNotDoubleCountDeviceIO() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-capture-test-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let repo = try DiskTraceRepository(url:directory.appendingPathComponent("trace.sqlite"))
    let root = DiskTraceMount(id:"root",name:"root",path:"/",device:"disk3s1",physicalDevices:["disk0"])
    let target = DiskTraceTarget(id:"root",name:"root",kind:.volume,mounts:[root],allMounts:[root],physicalDevices:["disk0"])
    let now = Date()
    let capture = DiskTraceCapture(repository:repo,target:target,startedAt:now.addingTimeInterval(-86_400))
    let records = [
        "12:34:56.250000 write F=3 B=4096 /Users/alice/file 0.000120 Tool.9988",
        "12:34:56.250000 write F=4 B=8192 /dev/null 0.000120 Tool.9988",
        "12:34:56.250000 WrData D=0x0000 B=4096 /dev/disk3s1 /Users/alice/file 0.000120 Tool.9988",
        "12:34:56.250000 WrData D=0x0000 B=8192 /dev/NOTFOUND /dev/null 0.000120 Tool.9988",
        "12:34:56.250000 read F=3 /Users/alice/file 0.000120 Tool.9988"
    ].map { TraceHelperRecord(line:$0,process:TraceHelperProcessIdentity(pid:1,startAbstime:1,displayName:"Tool")) }
    try await capture.consume(TraceHelperDrainPayload(records:records,droppedRecordCount:0,isFinished:true,exitCode:0),at:now)
    let totals = try await repo.totals(DiskTraceQuery())
    #expect(totals.writeBytes == 4_096)
    #expect(totals.unknownBytes == 1)
    var deviceQuery = DiskTraceQuery();deviceQuery.layer = "device"
    #expect(try await repo.totals(deviceQuery).writeBytes == 4_096)
    let quality = try await repo.qualities()
    #expect(quality.contains { $0.reason == "excludedSpecial" })
    #expect(quality.contains { $0.reason == "unknownDevice" })
}

@Test func diskTraceUnmountedPhysicalTargetRetainsConfirmedPathlessIO() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-unmounted-test-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let repo = try DiskTraceRepository(url:directory.appendingPathComponent("trace.sqlite"))
    let target = DiskTraceTarget(id:"disk:10",name:"Drive",kind:.physicalDisk,
        mounts:[],allMounts:[],physicalDevices:["disk6"],registryID:10)
    let capture = DiskTraceCapture(repository:repo,target:target,startedAt:Date().addingTimeInterval(-86_400))
    let rows = ["12:34:56.250000 WrData D=0 B=4096 /dev/disk6 0.000120 Tool.9988"].map { TraceHelperRecord(line:$0,process:nil) }
    try await capture.consume(.init(records:rows,droppedRecordCount:0,isFinished:true,exitCode:0),at:Date())
    #expect(try await repo.totals(DiskTraceQuery()).writeBytes == 0)
    var query = DiskTraceQuery();query.layer = "device"
    #expect(try await repo.totals(query).writeBytes == 4096)
    #expect(try await repo.events(query).first?.path == nil)
    #expect(try await repo.ranks(.file,query:query).isEmpty)
}

@Test func diskTraceCSVExportsEveryFilteredPage() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-export-test-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let repo = try DiskTraceRepository(url:directory.appendingPathComponent("trace.sqlite"))
    try await repo.append((0..<1_205).map { index in
        DiskTraceEvent(timestamp:Date(timeIntervalSince1970:Double(index)),operation:"write",layer:"request",direction:"write",bytes:100,path:"/Users/alice/file",device:nil,process:.init(id:"1:1",name:"Tool",pid:1,startAbstime:1),attribution:"target")
    })
    var query = DiskTraceQuery();query.start = Date(timeIntervalSince1970:100);query.page = 3
    let csv = directory.appendingPathComponent("report.csv")
    try await DiskTraceExporter.writeCSV(repository:repo,query:query,to:csv,fullPaths:false)
    let text = try String(contentsOf:csv,encoding:.utf8)
    #expect(text.components(separatedBy:"\r\n").count == 1_107)
    #expect(!text.contains("alice"))
    #expect(text.contains("/Users/~/file"))
}

@Test func diskTraceCaptureMatchesMountBeforeCanonicalizingDataPath() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-mount-test-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let system = DiskTraceMount(id:"system",name:"System",path:"/",device:"disk3s1",physicalDevices:["disk0"])
    let data = DiskTraceMount(id:"data",name:"Data",path:"/System/Volumes/Data",device:"disk3s5",physicalDevices:["disk0"])
    let rows = [
        "12:34:56.250000 write F=3 B=100 /usr/bin/tool 0.000120 Tool.9988",
        "12:34:56.250000 write F=4 B=200 /System/Volumes/Data/Users/test/db 0.000120 Tool.9988"
    ].map { TraceHelperRecord(line:$0,process:nil) }
    for selected in [system,data] {
        let repo = try DiskTraceRepository(url:directory.appendingPathComponent(selected.id+".sqlite"))
        let target = DiskTraceTarget(id:selected.id,name:selected.name,kind:.volume,mounts:[selected],allMounts:[system,data],physicalDevices:["disk0"])
        let capture = DiskTraceCapture(repository:repo,target:target,startedAt:Date().addingTimeInterval(-86_400))
        try await capture.consume(.init(records:rows,droppedRecordCount:0,isFinished:true,exitCode:0),at:Date())
        #expect(try await repo.totals(DiskTraceQuery()).writeBytes == (selected.id == "system" ? 100 : 200))
        if selected.id == "data" { #expect(try await repo.events(DiskTraceQuery()).first?.path == "/Users/test/db") }
    }
}

@MainActor @Test func diskTracePDFSeparatesAllLayersAndExcludesFailedBytes() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-pdf-layer-test-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let repo = try DiskTraceRepository(url:directory.appendingPathComponent("trace.sqlite"))
    let process = DiskTraceProcess(id:"1:1",name:"Tool",pid:1,startAbstime:1)
    let now = Date()
    try await repo.append([
        .init(timestamp:now,operation:"write",layer:"request",direction:"write",bytes:111,path:"/tmp/request",device:nil,process:process,attribution:"target"),
        .init(timestamp:now,operation:"wrdata",layer:"device",direction:"write",bytes:222,path:"/tmp/device",device:"/dev/disk3",process:process,attribution:"target"),
        .init(timestamp:now,operation:"write",layer:"request",direction:"write",bytes:999,path:"/tmp/failed",device:nil,process:process,attribution:"target",succeeded:false)
    ])
    let target = DiskTraceTarget(id:"root",name:"Root",kind:.volume,mounts:[],allMounts:[],physicalDevices:[])
    let report = DiskTraceReport(id:UUID(),target:target,startedAt:now)
    var query = DiskTraceQuery();query.layer = "all";query.includeDiagnostics = true;query.direction = "write"
    let text = try await DiskTraceExporter.pdfText(repository:repo,report:report,query:query,fullPaths:false,language:.english)
    #expect(text.contains("File requests"))
    #expect(text.contains("Lower-level I/O events") || text.contains(L10n.text("底层 I/O 事件",language:.english)))
    #expect(text.contains(ByteRateFormatter.bytes(111)) && text.contains(ByteRateFormatter.bytes(222)))
    #expect(!text.contains(ByteRateFormatter.bytes(333)))
    #expect(!text.contains("/tmp/failed"))
}

@MainActor @Test func diskTraceSavedPackageReopensAndRejectsEscapingLinks() async throws {
    let source = FileManager.default.temporaryDirectory.appendingPathComponent("trace-import-test-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:source,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:source) }
    let repo = try DiskTraceRepository(url:source.appendingPathComponent("input.sqlite"))
    let mount = DiskTraceMount(id:"root",name:"root",path:"/",device:"disk3s1",physicalDevices:["disk0"])
    var report = DiskTraceReport(id:UUID(),target:.init(id:"root",name:"root",kind:.volume,mounts:[mount],allMounts:[mount],physicalDevices:["disk0"]),startedAt:Date())
    report.endReason = "snapshot"
    let package = source.appendingPathComponent("report.fdktrace")
    try FileManager.default.createDirectory(at:package,withIntermediateDirectories:true)
    try JSONEncoder().encode(report).write(to:package.appendingPathComponent("manifest.json"))
    try await repo.snapshot(to:package.appendingPathComponent("trace.sqlite"))
    let coordinator = DiskTraceCoordinator(registry:TraceActivityRegistry())
    let imported = await coordinator.importReport(from:package)
    #expect(imported?.state == "snapshot")
    #expect(imported?.report?.id != report.id)
    try FileManager.default.removeItem(at:package.appendingPathComponent("trace.sqlite"))
    try FileManager.default.createSymbolicLink(at:package.appendingPathComponent("trace.sqlite"),withDestinationURL:repo.url)
    #expect(await coordinator.importReport(from:package) == nil)
    await coordinator.cleanup()
}


@MainActor @Test func diskTraceReportRendersSixPagesAndMinimumWindow() async throws {
    guard ProcessInfo.processInfo.environment["FDK_TRACE_RENDER_TEST"] == "1" else { return }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdk-trace-render-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    let repo = try DiskTraceRepository(url:root.appendingPathComponent("trace.sqlite"))
    let began = Date().addingTimeInterval(-60)
    var fixtureEvents: [DiskTraceEvent] = []
    for index in 0..<600 {
        let direction = index%3 == 0 ? "read" : "write"
        let process = DiskTraceProcess(id:"\(index%9):1",name:"Process \(index%9)",pid:Int32(index%9+1),startAbstime:1,
            applicationID:index%3 == 0 ? "App" : nil,applicationName:index%3 == 0 ? "Example App" : nil)
        let path = "/Users/fixture/Projects/Project \(index%7)/Long directory/file-\(index%31).sqlite"
        fixtureEvents.append(DiskTraceEvent(timestamp:began.addingTimeInterval(Double(index%60)),operation:direction,
            layer:"request",direction:direction,bytes:UInt64(index*1024),path:path,device:"/dev/disk3s1",process:process,attribution:"target"))
    }
    try await repo.append(fixtureEvents)
    let mount = DiskTraceMount(id:"root",name:"Macintosh HD",path:"/",device:"disk3s1",physicalDevices:["disk0"])
    var report = DiskTraceReport(id:UUID(),target:.init(id:"root",name:"Macintosh HD",kind:.volume,mounts:[mount],allMounts:[mount],physicalDevices:["disk0"]),startedAt:began)
    report.endedAt = Date(); report.totals = try await repo.totals(DiskTraceQuery())
    let coordinator = DiskTraceCoordinator(registry:TraceActivityRegistry())
    let session = DiskTraceSession(report:report,repository:repo,registry:coordinator.registry,root:root)
    func render(_ model:DiskTraceReportModel,scheme:ColorScheme,width:CGFloat,height:CGFloat,suffix:String = "") async throws {
        let host = NSHostingView(rootView:DiskTraceReportView(session:session,coordinator:coordinator,model:model).environment(\.colorScheme,scheme))
        host.frame = NSRect(x:0,y:0,width:width,height:height)
        let window = NSWindow(contentRect:host.frame,styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.contentView = nil;window.close() }
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for:.milliseconds(30)) }
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in:host.bounds))
        host.cacheDisplay(in:host.bounds,to:bitmap)
        let data = try #require(bitmap.representation(using:.png,properties:[:]))
        let name = "fdk-trace-\(model.page.id)-\(scheme == .light ? "light" : "dark")\(suffix).png"
        let output = ProcessInfo.processInfo.environment["FDK_TRACE_RENDER_OUTPUT"] ?? "/tmp"
        try data.write(to: URL(fileURLWithPath: output).appendingPathComponent(name))
        #expect(host.fittingSize.width <= width + 1,"\(model.page.id)\(suffix), \(scheme), \(width)×\(height)")
        #expect(host.fittingSize.height <= height + 1,"\(model.page.id)\(suffix), \(scheme), \(width)×\(height)")
    }
    for scheme in [ColorScheme.light,.dark] {
        for page in DiskTracePage.allCases {
            let model = DiskTraceReportModel(); model.page = page; model.refresh(repository:repo,force:true)
            for _ in 0..<40 where model.loading { try await Task.sleep(for:.milliseconds(10)) }
            #expect(!model.loading)
            try await render(model,scheme:scheme,width:1280,height:840)
            try await render(model,scheme:scheme,width:960,height:680,suffix:"-compact")
            if [.directories,.processes,.files].contains(page),let row = model.rows.first {
                model.select(row)
                for _ in 0..<40 where model.detailLoading { try await Task.sleep(for:.milliseconds(10)) }
                try await render(model,scheme:scheme,width:960,height:680,suffix:"-detail")
                if page == .directories {
                    try await render(model,scheme:scheme,width:1600,height:840,suffix:"-docked-detail")
                }
            }
            if page == .events {
                model.query.search = "Long directory"
                model.query.processID = "0:1"
                model.refresh(repository:repo,force:true)
                for _ in 0..<40 where model.loading { try await Task.sleep(for:.milliseconds(10)) }
                try await render(model,scheme:scheme,width:960,height:680,suffix:"-filtered")
            }
        }
    }
}

@MainActor @Test func diskTraceExportPackageRoundTripsStableSnapshot() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdk-package-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    let repo = try DiskTraceRepository(url:root.appendingPathComponent("live.sqlite"))
    let mount = DiskTraceMount(id:"root",name:"Root",path:"/",device:"disk3s1",physicalDevices:["disk0"])
    let report = DiskTraceReport(id:UUID(),target:.init(id:"root",name:"Root",kind:.volume,mounts:[mount],allMounts:[mount],physicalDevices:["disk0"]),startedAt:Date())
    let event = DiskTraceEvent(timestamp:Date(),operation:"write",layer:"request",direction:"write",bytes:99,
        path:"/Users/alice/test.db",device:nil,process:.init(id:"1:1",name:"Tool",pid:1,startAbstime:1),attribution:"target")
    try await repo.append([event])
    let package = root.appendingPathComponent("snapshot.fdktrace")
    try await DiskTraceExporter.export(repository:repo,report:report,query:DiskTraceQuery(),format:.report,fullPaths:true,language:.english,to:package)
    try await repo.append([event])
    let saved = try JSONDecoder().decode(DiskTraceReport.self,from:Data(contentsOf:package.appendingPathComponent("manifest.json")))
    #expect(saved.totals.events == 1 && saved.totals.writeBytes == 99)
    #expect(saved.endReason == "snapshot")
    let savedDB = try DiskTraceRepository(url:package.appendingPathComponent("trace.sqlite"),readOnly:true)
    #expect(try await savedDB.totals(DiskTraceQuery()).events == 1)
    let pdf = root.appendingPathComponent("report.pdf")
    try await DiskTraceExporter.export(repository:repo,report:report,query:DiskTraceQuery(),format:.pdf,fullPaths:false,language:.english,to:pdf)
    let document = try #require(PDFDocument(url:pdf))
    #expect(document.string?.contains("alice") == false)
    #expect(document.string?.contains("Tool") == true)
    let coordinator = DiskTraceCoordinator(registry:TraceActivityRegistry())
    let reopened = await coordinator.importReport(from:package)
    #expect(reopened?.report?.totals.events == 1)
    await coordinator.cleanup()
}

@Test func diskTraceSnapshotAliasRequiresMatchingUUIDEvidence() throws {
    let data = try PropertyListSerialization.data(fromPropertyList:["Snapshots":[["SnapshotUUID":"ABC-123"]]],format:.xml,options:0)
    #expect(DiskTraceLaunch.snapshotList(data,contains:"abc-123"))
    #expect(!DiskTraceLaunch.snapshotList(data,contains:"DEF-456"))
    #expect(!DiskTraceLaunch.snapshotList(Data(),contains:"ABC-123"))
}

@MainActor private final class DiskReportService: TraceHelperServiceManaging {
    var status:TraceHelperRegistrationStatus { .enabled }
    func register() throws {}
    func cleanupLegacyServices() async throws {}
    func unregister() throws {}
    func unregisterAndWait() async throws {}
    func openSystemSettings() {}
}
@MainActor private final class DiskReportRegistration: TraceHelperRegistrationPersisting {
    var lastHealthyFingerprint:String?
    var autoRepairAttemptedFingerprint:String?
}
private actor DiskReportTransport: TraceHelperTransporting {
    var finished = false
    var remaining = 300
    var duration:Int?
    let natural:Bool
    init(natural:Bool) { self.natural = natural }
    func ping(clientProtocolVersion:Int,timeout:Duration) async throws -> (Int,String) { (8,"ready") }
    func startTrace(maximumDurationSeconds:Int,processIdentifiers:[Int32]) async throws -> String { "test" }
    func startSystemTrace(maximumDurationSeconds:Int) async throws -> String { duration = maximumDurationSeconds;return "test" }
    func finishTrace(sessionID:String) async throws { finished = true }
    func stopTrace(sessionID:String) async throws { finished = true }
    nonisolated func invalidate() {}
    func drainTrace(sessionID:String,maximumRecordCount:Int) async throws -> TraceHelperDrainPayload {
        if !finished && !natural { return .init(records:[],droppedRecordCount:0,isFinished:false,exitCode:nil) }
        try await Task.sleep(for:.milliseconds(15))
        var calendar = Calendar(identifier:.gregorian);calendar.timeZone = .current
        let c = calendar.dateComponents([.hour,.minute,.second],from:Date())
        let time = String(format:"%02d:%02d:%02d.900000",c.hour!,c.minute!,c.second!)
        let count = min(100,remaining);remaining -= count
        let rows = (0..<count).map { index in TraceHelperRecord(
            line:time+" write F=3 B=100 /Users/fixture/file-\(remaining+index) 0.000120 Tool.9988",process:nil) }
        return .init(records:rows,droppedRecordCount:0,hasMoreRecords:remaining > 0,isFinished:remaining == 0,exitCode:remaining == 0 ? 0 : nil)
    }
}

@MainActor @Test func diskTraceSessionFinalizesAllTailBeforeReleasingLease() async throws {
    for natural in [false,true] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdk-session-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let mount = DiskTraceMount(id:"root",name:"Root",path:"/",device:"disk3s1",physicalDevices:["disk0"])
        let target = DiskTraceTarget(id:"root",name:"Root",kind:.volume,mounts:[mount],allMounts:[mount],physicalDevices:["disk0"])
        let launch = DiskTraceLaunch(volume:nil,diskID:1,diskBSDName:"disk0",name:"Root",volumes:[])
        let transport = DiskReportTransport(natural:natural)
        let helper = TraceHelperController(service:DiskReportService(),transport:transport,
            registrationStore:DiskReportRegistration(),bundleURL:URL(fileURLWithPath:"/Applications/FindDiskKiller.app"),
            retryDelay:.milliseconds(1),packagedServicePresenceOverride:true)
        let registry = TraceActivityRegistry()
        let session = DiskTraceSession(launch:launch,registry:registry,root:root,helper:helper,resolveTarget:{ target })
        session.start()
        let deadline = ContinuousClock.now.advanced(by:.seconds(5))
        while session.state != "running" && session.isActive && ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(5)) }
        #expect(!registry.canStartTrace)
        if !natural { session.requestStop(); #expect(!registry.canStartTrace) }
        while session.isActive && ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(5)) }
        #expect(session.state == "completed")
        #expect(session.report?.totals.events == 300)
        #expect(session.report?.totals.writeBytes == 30_000)
        #expect(session.report?.endReason == (natural ? "durationLimit" : "userStopped"))
        #expect(await transport.duration == 3_600)
        #expect(registry.canStartTrace)
    }
}

@MainActor @Test func diskTraceCloseBeforeWindowTaskCancelsCleanly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdk-no-start-"+UUID().uuidString)
    let launch = DiskTraceLaunch(volume:nil,diskID:1,diskBSDName:"disk0",name:"Root",volumes:[])
    let registry = TraceActivityRegistry()
    let session = DiskTraceSession(launch:launch,registry:registry,root:root)
    session.requestStop(reason:"windowClosed")
    session.start()
    #expect(!session.isActive)
    #expect(session.repository == nil)
    #expect(registry.canStartTrace)
}

@Test func diskTraceDisconnectDoesNotContinueOnSameNameReplacement() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdk-disconnect-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    let repo = try DiskTraceRepository(url:root.appendingPathComponent("trace.sqlite"))
    let mount = DiskTraceMount(id:"volume-one",name:"Drive",path:"/Volumes/Drive",device:"disk7s1",physicalDevices:["disk6"])
    let target = DiskTraceTarget(id:"disk:10",name:"Drive",kind:.physicalDisk,mounts:[mount],allMounts:[mount],physicalDevices:["disk6"],registryID:10)
    let capture = DiskTraceCapture(repository:repo,target:target,startedAt:Date().addingTimeInterval(-60))
    func snapshot(_ id:UInt64?) -> SystemSnapshot {
        let disks = id.map { [RawDiskCounter(registryID:$0,name:"Drive",bytesRead:0,bytesWritten:0,
            readOperations:0,writeOperations:0,capacity:1_000_000,bsdName:"disk6",isPhysical:true)] } ?? []
        return SystemSnapshot(date:Date(),uptime:1,processes:[],disks:disks,volumes:[],
            cpuUserTicks:0,cpuSystemTicks:0,cpuNiceTicks:0,cpuIdleTicks:0,networkInterfaces:[],
            cpuStatsAvailable:false,networkInterfacesAvailable:false,processNetworkAvailable:false)
    }
    #expect(try await capture.sample(snapshot(10)))
    #expect(try await !capture.sample(snapshot(nil)))
    #expect(try await !capture.sample(snapshot(11)))
}

@Test func diskTraceMalformedAndFailedEventsKeepStructuredEvidence() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdk-evidence-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    let repo = try DiskTraceRepository(url:root.appendingPathComponent("trace.sqlite"))
    let mount = DiskTraceMount(id:"root",name:"Root",path:"/",device:"disk3s1",physicalDevices:["disk0"])
    let target = DiskTraceTarget(id:"root",name:"Root",kind:.volume,mounts:[mount],allMounts:[mount],physicalDevices:["disk0"])
    let capture = DiskTraceCapture(repository:repo,target:target,startedAt:Date().addingTimeInterval(-86_400))
    let records = ["12:34:56.000000 write F=5 B=100 /Users/fixture/a 0.000120 Tool.9988",
        "12:34:56.000000 write F=5 B=999 [5] /Users/fixture/a 0.000120 Tool.9988",
        "12:34:56.000000 read F=5 malformed-row"].map { TraceHelperRecord(line:$0,process:nil) }
    try await capture.consume(.init(records:records,droppedRecordCount:0,isFinished:true,exitCode:0),at:Date())
    #expect(try await repo.totals(DiskTraceQuery()).writeBytes == 100)
    var query = DiskTraceQuery();query.includeDiagnostics = true;query.diagnosticReason = "format"
    #expect(try await repo.events(query).first?.operation == "read")
    query.diagnosticReason = "failed"
    #expect(try await repo.events(query).first?.bytes == 999)
}
