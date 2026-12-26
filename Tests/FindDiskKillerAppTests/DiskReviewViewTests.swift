import AppKit
import Darwin
import SwiftUI
import Testing
@testable import FindDiskKillerApp
@testable import FindDiskKillerCore

@Test func diskReviewPlotSelectsIntervalsAndPreservesGaps() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let rows: [DiskInterval] = [0, 1, 3].map { (i: Int) -> DiskInterval in
        let t = start.addingTimeInterval(Double(i) * 15)
        return DiskInterval(start: t, end: t.addingTimeInterval(15),
                     read: UInt64(i + 5), write: UInt64(2 * i), operations: 7)
    }
    let plot = ReviewPlot(rows: rows, range: .live, end: start.addingTimeInterval(60))
    #expect(plot.index(at: 0.15) == 0)
    #expect(plot.index(at: 0.60) == nil)
    #expect(plot.index(at: 1) == 2)
    #expect(plot.totals(1...2).0 == 14)
    #expect(plot.totals(1...2).1 == 8)
    #expect(plot.totals(nil).2 == 21)
    let reset = ReviewPlot(rows: [
        .init(start: start, end: start.addingTimeInterval(1), read: 0, write: 1_000_000_000),
        .init(start: start.addingTimeInterval(2), end: start.addingTimeInterval(3), read: 0, write: 0)
    ], range: .live, end: start.addingTimeInterval(3))
    #expect(reset.recentRates(end: start.addingTimeInterval(3))?.write == 0)
    #expect(plot.recentRates(end: start.addingTimeInterval(60))?.seconds == 15)
    #expect(plot.recentRates(end: start.addingTimeInterval(65)) == nil)
    let slow = (1...11).map { i -> DiskInterval in
        let at = start.addingTimeInterval(Double(i * 57))
        return DiskInterval(start: at.addingTimeInterval(-57), end: at, read: 57, write: 114)
    }
    let end = start.addingTimeInterval(627)
    let ten = ReviewPlot(rows: slow, range: .tenMinutes, end: end)
    #expect(ten.duration == 627 && ten.x(start) == 0 && ten.x(end) == 1)
    #expect(ten.recentRates(end: end)?.seconds == 57 && ten.recentRates(end: end)?.write == 2)
}

@MainActor @Test func diskReviewRendersNativeViews() async throws {
    guard let folder = ProcessInfo.processInfo.environment["FDK_REVIEW_RENDER_OUTPUT"] else { return }
    let output = URL(fileURLWithPath: folder, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let old = UserDefaults.standard.string(forKey: "appLanguage")
    defer { UserDefaults.standard.set(old, forKey: "appLanguage") }
    let store = MonitorStore()
    let now = Date()
    let history = HistoryModel(databaseURL: temp.appendingPathComponent("review.sqlite3"))
    let coordinator = DiskTraceCoordinator(registry: TraceActivityRegistry())
    var r: UInt64 = 0, w: UInt64 = 0
    func sample(_ tick: Int) {
        r += UInt64(abs(sin(Double(tick) / 4)) * 2_000_000)
        w += UInt64(abs(cos(Double(tick) / 2)) * 3_000_000) + (tick % 13 == 0 ? 7_000_000 : 0)
        let disks = ["Apple SSD", "Projects · Studio External NVMe Drive – Production Workspaces"].enumerated().map { i, name in
            RawDiskCounter(registryID: UInt64(i + 99), name: name, bytesRead: r, bytesWritten: w,
                readOperations: UInt64(tick * 78), writeOperations: UInt64(tick * 106), capacity: 1_000_000_000_000,
                bsdName: "diskReview\(i)", isPhysical: true)
        }
        let processes = ["Studio", "Editor", "Archive Utility"].enumerated().map { i, name in
            RawProcessCounter(pid: Int32(i+300), startAbstime: 1, name: name, path: "/usr/bin/" + name,
                cpuTimeNanoseconds: UInt64(tick * 100_000), bytesRead: r, bytesWritten: w * UInt64(i+1),
                networkBytesReceived: nil, networkBytesSent: nil)
        }
        store.ingest(SystemSnapshot(date: now.addingTimeInterval(Double(tick - 60)), uptime: Double(tick),
            processes: processes, disks: disks, volumes: [], cpuUserTicks: 2, cpuSystemTicks: 1, cpuNiceTicks: 0,
            cpuIdleTicks: 9, networkInterfaces: [], cpuStatsAvailable: false,
            networkInterfacesAvailable: false, processNetworkAvailable: false))
    }
    for tick in 0...60 { sample(tick) }
    await store.waitForPendingProcessSummary()
    let data = store.diskReview(range: .live)
    let record = OpenFileRecord(pid: 314, fileDescriptor: 4, device: 1, inode: 2, path: "archive-session.tmp",
        fileSize: 536870912, linkCount: 0, allocatedBytes: 2097152, vnodeType: 1, accessMode: .readWrite)
    let report = DeletedFileReport(snapshot: OpenFileSnapshot(capturedAt: now, records: [record], state: .partial,
        observedVnodeCount: 3, unreadableCount: 0, sampledProcessCount: 2, requestedProcessCount: 3,
        permissionLimited: true, budgetLimited: false))
    let populated = HistoryModel(databaseURL: temp.appendingPathComponent("populated.sqlite3"))
    let recorder = try #require(populated.recorder)
    await recorder.updateConfiguration(.init(isEnabled: true))
    let epoch = Int(now.timeIntervalSince1970) / 900 * 900
    for i in 1...580 where !(130...198).contains(i) && !(331...362).contains(i) {
        let write = UInt64(abs(sin(Double(i)/23)) * 500_000_000) + (i % 17 == 4 ? 3_000_000_000 : 0)
        let read = UInt64(abs(cos(Double(i)/31)) * 800_000_000)
        let timestamp = Date(timeIntervalSince1970: Double(epoch - (581-i)*900 + 885))
        let sample = HistorySample(timestamp: timestamp, duration: 35, diskReadBytes: read, diskWriteBytes: write,
            cpuPercent: nil, networkReceiveBytes: 0, networkSendBytes: 0, applications: [], devices: i % 37 == 0 ? [] : [
                HistoryDeviceSample(identity: "test-disk", name: "Projects SSD", readBytes: read, writeBytes: write)])
        await recorder.record(sample)
    }
    await recorder.flush()
    let complete = DeletedFileReport(snapshot: OpenFileSnapshot(capturedAt: now, records: [], state: .complete,
        observedVnodeCount: 2, unreadableCount: 0, sampledProcessCount: 1, requestedProcessCount: 1,
        permissionLimited: false, budgetLimited: false))
    let gesture = DiskReviewSession()
    var tick = 60
    var picked: ClosedRange<Int>? { gesture.selection }
    func render<V: View>(_ view: V, _ name: String, _ scheme: ColorScheme, _ width: CGFloat, _ height: CGFloat,
                         beforeRefresh: (() throws -> Void)? = nil) async throws {
        let host = NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(InstrumentInk.canvas).environment(\.colorScheme, scheme)
            .environment(\.instrumentReduceMotion, scheme == .dark).environment(coordinator))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        if name.hasSuffix("-gesture") || name.hasSuffix("-real") {
            window.setFrameOrigin(NSPoint(x: -5000, y: 0))
            window.makeKeyAndOrderFront(nil)
        }
        defer { window.contentView = nil; window.close() }
        func capture(_ suffix: String) throws {
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: output.appendingPathComponent(name + suffix + ".png"))
        }
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(32)) }
        try capture("")
        if name.hasSuffix("-gesture") {
            func findSurface(_ view: NSView) -> ReviewPointerView? {
                if let surface = view as? ReviewPointerView { return surface }
                for child in view.subviews { if let found = findSurface(child) { return found } }
                return nil
            }
            let surface = try #require(findSurface(host))
            #expect(surface.bounds.width > 300 && surface.bounds.height > 100)
            func mouse(_ type: NSEvent.EventType, _ x: CGFloat) throws {
                let position = surface.convert(NSPoint(x: x, y: 80), to: nil)
                let event = try #require(NSEvent.mouseEvent(with: type, location: position, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                let target = try #require(host.hitTest(position))
                try #require(target === surface)
                switch type {
                case .leftMouseDown: target.mouseDown(with: event)
                case .leftMouseDragged: target.mouseDragged(with: event)
                case .leftMouseUp: target.mouseUp(with: event)
                case .mouseMoved: target.mouseMoved(with: event)
                default: break
                }
            }
            try mouse(.mouseMoved, 120)
            try await Task.sleep(for: .milliseconds(50))
            try capture("-hover")
            try mouse(.leftMouseDown, 100)
            try mouse(.leftMouseUp, 100)
            try await Task.sleep(for: .milliseconds(50))
            #expect(picked?.count == 1)
            try mouse(.leftMouseDown, 100)
            try await Task.sleep(for: .milliseconds(18))
            try mouse(.leftMouseDragged, 145)
            try mouse(.leftMouseDragged, 280)
            try await Task.sleep(for: .milliseconds(18))
            try mouse(.leftMouseUp, 280)
            print("Native chart drag", name, "intervals", picked?.count ?? 0)
            try await Task.sleep(for: .milliseconds(25))
            try capture("-start")
            try await Task.sleep(for: .milliseconds(50))
            try capture("-transition")
            try await Task.sleep(for: .milliseconds(230))
            try capture("-settled")
            #expect((picked?.count ?? 0) > 2)
            let previous = picked?.count ?? 0
            let frozen = try #require(gesture.frozen)
            tick += 1
            sample(tick)
            try await Task.sleep(for: .milliseconds(50))
            #expect(gesture.frozen?.end == frozen.end)
            #expect(store.diskReview(range: .live).end > frozen.end)
            try capture("-freeze")
            func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags) throws {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
                NSApplication.shared.sendEvent(event)
            }
            try key(124, "\u{F703}", [.shift, .function, .numericPad])
            try await Task.sleep(for: .milliseconds(35))
            #expect(picked?.count == previous + 1)
            try key(53, "\u{1B}", [])
            try await Task.sleep(for: .milliseconds(210))
            #expect(picked == nil && gesture.frozen == nil)
            try capture("-reset-210ms")
            try await Task.sleep(for: .milliseconds(280))
            try capture("-reset")
            for range in [DiskReviewRange.month, .today, .tenMinutes, .week] {
                gesture.range = range
                try await Task.sleep(for: .milliseconds(8))
            }
            for _ in 0..<100 where gesture.archive == nil { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(220))
            let archive = try #require(gesture.archive)
            #expect(archive.totals.count == 479 && archive.unresolved > 0)
            let choice = try #require(archive.devices.first)
            gesture.device = choice
            try await Task.sleep(for: .milliseconds(210))
            try capture("-history")
            if scheme == .dark {
                await populated.clearSavedHistory()
                try await Task.sleep(for: .milliseconds(240))
                #expect(gesture.archive?.totals.isEmpty == true && gesture.device == nil)
                try capture("-cleared")
            }
            gesture.range = .live
            gesture.device = nil
        }
        if name.hasSuffix("-real") {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            try #require(window.performKeyEquivalent(with: event))
            try await Task.sleep(for: .milliseconds(480))
            try capture("-result")
            try beforeRefresh?()
            try #require(window.performKeyEquivalent(with: event))
            try await Task.sleep(for: .milliseconds(380))
            try capture("-refresh")
        }
        // An unbounded fittingSize includes the entire scrollable page. Check the
        // minimum proposal as well as the actual constrained viewport instead.
        let minimum = NSHostingController(rootView: host.rootView).sizeThatFits(in: .zero)
        #expect(minimum.width <= width + 1, "\(name) minimum \(minimum.width)")
        #expect(minimum.height <= height + 1, "\(name) minimum \(minimum.height)")
        #expect(host.bounds.width <= width + 1 && host.bounds.height <= height + 1)
    }
    for scheme in [ColorScheme.light, .dark] {
        let narrow = scheme == .dark
        let lang = narrow ? "en" : "zh-Hans"
        UserDefaults.standard.set(lang, forKey: "appLanguage")
        let width: CGFloat = narrow ? 630 : 1000
        try await render(DisksView(store: store, history: history, preparing: true), lang + "-preparing", scheme, width, 760)
        try await render(DisksView(store: store, history: history), lang + "-disks", scheme, width, 760)
        let selected = DiskReviewSession()
        selected.device = data.devices.last
        selected.select(16...34, report: data, plot: ReviewPlot(rows: data.intervals(for: selected.device?.id), range: .live, end: data.end))
        try await render(DiskReviewPanel(store: store, history: history, session: selected)
            .padding(16).background(InstrumentInk.canvas), lang + "-selection", scheme, width, 600)
        let empty = DiskReviewSession()
        empty.range = .today
        try await render(DiskReviewPanel(store: store, history: history, session: empty)
            .padding(16).background(InstrumentInk.canvas), lang + "-empty", scheme, width, 432)
        try await render(DiskReviewPanel(store: store, history: populated, session: gesture)
            .padding(16), lang + "-gesture", scheme, width, 600)
        try await render(StorageMapDashboardHeader(analyzedBytes: 72_000_000_000, entryCount: 51201, volumeCount: 2,
            scannedAt: now, analysisActivity: nil, safeCleanupBytes: 1_000_000_000, isPresentingLiveResults: false,
            isAnalysisRunning: false, isStopping: false, canAnalyze: true, startAnalysis: {}, stopAnalysis: {},
            openSafeCleanup: {}).padding(20), lang + "-map", scheme, width, 200)
        try await render(StorageMapFirstRunView(candidates: [], errorMessage: nil, startAnalysis: {}),
                         lang + "-first", scheme, width, 550)
        try await render(DeletedFileInspector(store: store, selected: await store.inspectionTargets(matching: "Editor").first, result: complete),
                         lang + "-complete", scheme, 694, 480)
        try await render(DeletedFileInspector(store: store), lang + "-inspect", scheme, 694, 480)
        try await render(DeletedFileInspector(store: store, selected: await store.inspectionTargets(matching: "").first, result: report),
                         lang + "-partial", scheme, 694, 480)
        if !narrow {
            // Only inspect our own child, whose stdout holds the unlinked sparse file.
            let file = temp.appendingPathComponent("temp-export.cache")
            try Data(repeating: 30, count: 8192).write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 512 * 1024 * 1024)
            try handle.synchronize()
            let child = Process(), input = Pipe()
            child.executableURL = URL(fileURLWithPath: "/bin/cat")
            child.standardInput = input
            child.standardOutput = handle
            try child.run()
            defer {
                if child.isRunning {
                    try? input.fileHandleForWriting.close()
                    child.waitUntilExit()
                }
            }
            try handle.close()
            try FileManager.default.removeItem(at: file)
            var info = rusage_info_v4()
            let code = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(child.processIdentifier, RUSAGE_INFO_V4, $0)
                }
            }
            try #require(code == 0)
            let session = ProcessSession(pid: child.processIdentifier, startAbstime: info.ri_proc_start_abstime)
            let observed = try await OpenFileSampler().inspectDeletedFiles(sessions: [session])
            #expect(observed.files.count == 1 && observed.logical == 512 * 1024 * 1024)
            let fixture = MonitorStore()
            let process = RawProcessCounter(pid: session.pid, startAbstime: session.startAbstime, name: "cat", path: "/bin/cat",
                cpuTimeNanoseconds: 0, bytesRead: 0, bytesWritten: 0, networkBytesReceived: nil, networkBytesSent: nil)
            fixture.ingest(SystemSnapshot(date: now, uptime: 1, processes: [process], disks: [], volumes: [],
                cpuUserTicks: 0, cpuSystemTicks: 0, cpuNiceTicks: 0, cpuIdleTicks: 0, networkInterfaces: [],
                cpuStatsAvailable: false, networkInterfacesAvailable: false, processNetworkAvailable: false))
            let targets = await fixture.inspectionTargets(matching: "cat")
            let app = try #require(targets.first)
            try await render(DeletedFileInspector(store: fixture, selected: app), lang + "-real", scheme, 694, 480) {
                try input.fileHandleForWriting.close()
                child.waitUntilExit()
                #expect(child.terminationStatus == 0)
            }
        }
    }
}
