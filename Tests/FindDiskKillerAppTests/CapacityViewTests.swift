import AppKit
import SwiftUI
import Testing
@testable import FindDiskKillerApp
@testable import FindDiskKillerCore

@Test func capacityChartPreservesMissingTimeAndFindsSamples() async throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let rows: [CapacityBucket] = [0, 1, 288].map { i in
        let t = Int64(now.timeIntervalSince1970) - 86400 + Int64(i * 300)
        return .init(segment: 1, total: 5000, first: t, last: t, firstFree: 3000, lastFree: 3000,
                     minimum: 3000, maximum: 3000, samples: 1)
    }
    let report = CapacityReport(pools: [], selected: nil, range: .day, now: now, rows: rows)
    let plot = try await CapacityPlot(report: report)
    #expect(plot.nearest(0, tolerance: 0.01) == 0)
    #expect(plot.nearest(0.5, tolerance: 0.01) == nil)
    #expect(plot.selection(from: 0.2, to: 0.8, tolerance: 0.01) == nil)
    #expect(plot.selection(from: 0.6, to: 0.0, tolerance: 0.01) == 0...1)
    #expect(plot.nearest(1, tolerance: 0.01) == 2)
    #expect(plot.scales[.free]?.isolated.count == 1)
    #expect(report.hasGap(in: 0...2))
}

@Test func capacityAxesIncludeExtremesAndUseRoundIncrements() {
    for (minimum, maximum) in [(0, 0), (0, 1000), (1000, 1000), (0, 1), (999, 1000), (259, 550), (258, 293)] {
        let lower = Int64(minimum) * 1_000_000_000, upper = Int64(maximum) * 1_000_000_000
        let row = CapacityBucket(segment: 1, total: 1_000_000_000_000, first: 0, last: 300,
                                 firstFree: lower, lastFree: upper, minimum: lower, maximum: upper, samples: 2)
        for metric in CapacityMetric.allCases {
            let scale = CapacityPlot.Scale(rows: [row], metric: metric, start: 0, duration: 300)
            #expect(scale.low >= 0)
            #expect(scale.extent > 0)
            #expect((4...6).contains(scale.intervals))
            for available in [lower, upper] {
                let y = (metric.value(total: row.total, available: available) - scale.low) / scale.extent
                #expect(y >= -1e-12 && y <= 1 + 1e-12)
            }
            if metric == .utilization {
                #expect(scale.low + scale.extent <= 1 + 1e-12)
                if minimum == 259 {
                    #expect(scale.low == 0.4)
                    #expect(scale.extent == 0.4)
                    #expect(scale.digits == 0)
                }
            }
        }
    }
}

@MainActor @Test func capacityNativeInteraction() async throws {
    guard let output = ProcessInfo.processInfo.environment["FDK_CAPACITY_RENDER"] else { return }
    let directory = URL(fileURLWithPath: output, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let folder = ProcessInfo.processInfo.environment["FDK_REVIEW_TEST_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    let temp = (folder ?? directory).appending(path: UUID().uuidString)
    let key = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: key))
    let original = UserDefaults.standard.string(forKey: "appLanguage")
    defer {
        UserDefaults.standard.set(original, forKey: "appLanguage")
        defaults.removePersistentDomain(forName: key)
        try? FileManager.default.removeItem(at: temp)
    }
    defaults.set(true, forKey: "history.enabled")
    defaults.set(HistoryRetention.oneYear.rawValue, forKey: "history.retention")
    let history = HistoryModel(defaults: defaults, databaseURL: temp.appending(path: "capacity.sqlite3"))
    let recorder = try #require(history.recorder)
    let start = Int64(Date().timeIntervalSince1970) / 300 * 300 - 285 * 300
    let db = try #require(history.database)
    try await seedCapacityYear(database: db, endingAt: start, config: history.configuration)
    for minute in 0..<1425 where !(565..<650).contains(minute) {
        let epoch = start + Int64(minute * 60)
        let i = minute / 5
        let free = 290_000_000_000 - Int64(i) * 91_000_000 + Int64(sin(Double(i) / 9) * 2e9)
            - (i > 76 ? 16_000_000_000 : 0) + (i > 191 ? 9_500_000_000 : 0)
        let primary = CapacityReading(identity: "startup", name: "Macintosh HD", scope: .container, startup: true,
                                      total: 994_610_155_520, available: free)
        let secondary = CapacityReading(identity: "external", name: "Studio External Drive", scope: .volume, startup: false,
                                        total: 2_000_000_000_000, available: free + 200_000_000_000)
        let values = minute % 5 == 0 ? [primary, secondary].map { CapacityObservation(reading: $0, epoch: epoch, segment: 7) } : []
        let sample = HistorySample(timestamp: Date(timeIntervalSince1970: Double(epoch)), duration: 60,
            diskReadBytes: 210_000, diskWriteBytes: 300_000, cpuPercent: nil, networkReceiveBytes: 0, networkSendBytes: 0,
            applications: [.init(identity: "app", name: "Studio", readBytes: 0, writeBytes: 120_000, cpuTimeNanoseconds: 0,
                                 networkReceiveBytes: 0, networkSendBytes: 0)],
            devices: [.init(identity: "ssd-123", name: "Apple SSD", readBytes: 210_000, writeBytes: 300_000)])
        await recorder.record(sample, capacity: values)
    }
    await recorder.flush()
    let coordinator = DiskTraceCoordinator(registry: TraceActivityRegistry())
    let store = MonitorStore()
    store.start()
    defer { store.stop() }
    let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 1000, height: 820),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.contentView = nil; window.orderOut(nil); window.close() }
    for lang in ["de", "en", "zh-Hans"] {
        let narrow = lang != "zh-Hans"
        let width: CGFloat = lang == "de" ? 560 : narrow ? 630 : 1000
        let height: CGFloat = lang == "de" ? 600 : 820
        let session = CapacitySession()
        session.range = .day
        UserDefaults.standard.set(lang, forKey: "appLanguage")
        var openedMap = false, openedSettings = false
        func page(_ scheme: ColorScheme) -> some View {
            DisksView(store: store, history: history, openMap: { openedMap = true }, openSettings: { openedSettings = true },
                      capacity: session, selectedMode: .capacity)
                .environment(coordinator).environment(\.colorScheme, scheme)
                .environment(\.instrumentReduceMotion, narrow)
        }
        let host = NSHostingView(rootView: page(narrow ? .dark : .light))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.contentView = nil
        window.setContentSize(host.frame.size)
        window.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -5000, y: 0))
        window.makeKeyAndOrderFront(nil)
        func capture(_ name: String) throws {
            host.layoutSubtreeIfNeeded()
            #expect(host.bounds.width <= width + 1 && host.bounds.height <= height + 1)
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: lang + "-" + name + ".png"))
        }
        func find(_ view: NSView) -> ReviewPointerView? {
            if let found = view as? ReviewPointerView { return found }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        for _ in 0..<20 where session.plot == nil { try await Task.sleep(for: .milliseconds(40)) }
        try await Task.sleep(for: .milliseconds(180))
        try capture("trend")
        let chart = try #require(find(host))
        let frame = chart.convert(chart.bounds, to: nil)
        let chartBottom = height - frame.minY
        #expect(frame.width > 300)
        func checkChart() {
            #expect(find(host) === chart)
            #expect(chart.convert(chart.bounds, to: nil) == frame)
        }
        func click(_ x: CGFloat, _ y: CGFloat) throws {
            let point = NSPoint(x: x, y: host.bounds.height - y)
            let hit = try #require(host.hitTest(point))
            try #require(!(hit is NSButton))
            for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
        }
        print("Capacity chart", lang, frame)
        try click(width * 0.38, 162)
        try await Task.sleep(for: .milliseconds(55))
        #expect(session.metric == .used)
        try capture("switch")
        checkChart()
        try click(width * 0.61, 162)
        try await Task.sleep(for: .milliseconds(48))
        #expect(session.metric == .free)
        try click(82, 162)
        try await Task.sleep(for: .milliseconds(280))
        #expect(session.metric == .utilization)
        checkChart()
        try capture("reversed")
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) throws {
            let position = chart.convert(NSPoint(x: x * chart.bounds.width, y: 80), to: nil)
            let event = try #require(NSEvent.mouseEvent(with: type, location: position, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let target = try #require(host.hitTest(position))
            try #require(target === chart)
            switch type {
            case .mouseMoved: target.mouseMoved(with: event)
            case .leftMouseDown: target.mouseDown(with: event)
            case .leftMouseDragged: target.mouseDragged(with: event)
            default: target.mouseUp(with: event)
            }
        }
        try mouse(.mouseMoved, 0.8)
        try await Task.sleep(for: .milliseconds(60))
        try capture("hover")
        try mouse(.leftMouseDown, 0.22)
        try mouse(.leftMouseDragged, 0.33)
        try await Task.sleep(for: .milliseconds(55))
        try capture("drag")
        checkChart()
        try mouse(.leftMouseUp, 0.33)
        try await Task.sleep(for: .milliseconds(350))
        let old = try #require(session.selection)
        #expect(old.count > 15)
        try capture("selection")
        checkChart()
        func send(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            NSApplication.shared.sendEvent(event)
        }
        try send(124, "\u{F703}", [.shift, .function, .numericPad])
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.selection?.count == old.count + 1)
        try send(53, "\u{1B}", [])
        try await Task.sleep(for: .milliseconds(65))
        #expect(session.selection == nil)
        try await Task.sleep(for: .milliseconds(210))
        checkChart()
        if height >= 820 {
            let best = try #require(session.plot?.report.changes.first)
            // Below 772pt the period list follows the overview instead of sitting next to it.
            let beside = width >= 830
            try click(beside ? width / 2 : 130, chartBottom + (beside ? 166 : 256))
            try await Task.sleep(for: .milliseconds(300))
            #expect(session.selection == best.span)
            checkChart()
            try capture("picked")
            try send(124, "\u{F703}", [.shift, .function, .numericPad])
            try await Task.sleep(for: .milliseconds(70))
            #expect(session.selection?.count == best.span.count + 1)
            try click(width - 85, chartBottom + 54)
            try await Task.sleep(for: .milliseconds(250))
            #expect(session.selection == nil)
        }
        // A quick reversal must not let an obsolete report replace the final range.
        let rangeRight = frame.maxX + 92 - 38 - 3
        let panelWidth = frame.width + 92 + 32
        let segments = min(310, max(240, panelWidth - 320)) - 6
        let segment = min(segments / 4, (segments - 72) / 3)
        try click(rangeRight - 2.5 * segment, 104)
        try await Task.sleep(for: .milliseconds(25))
        #expect(session.range == .week)
        try click(rangeRight - 1.5 * segment, 104)
        try await Task.sleep(for: .milliseconds(25))
        #expect(session.range == .month)
        try click(rangeRight - 0.5 * segment, 104)
        for _ in 0..<40 where session.plot?.report.range != .year { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(340))
        #expect(session.plot?.report.range == .year)
        try capture("year")
        checkChart()
        if !narrow {
            window.appearance = NSAppearance(named: .darkAqua)
            host.rootView = page(.dark)
            try await Task.sleep(for: .milliseconds(320))
            try capture("year-dark")
            checkChart()
            window.appearance = NSAppearance(named: .aqua)
            host.rootView = page(.light)
            try await Task.sleep(for: .milliseconds(320))
            checkChart()
        }
        try mouse(.mouseMoved, 0.31)
        try await Task.sleep(for: .milliseconds(50))
        try capture("year-hover")
        session.poolID = session.plot?.report.pools.last?.id
        session.metric = .free
        session.range = .year
        session.range = .day
        try await Task.sleep(for: .milliseconds(480))
        #expect(session.plot?.report.selected?.scope == .volume)
        try capture("external")
        if lang == "zh-Hans" {
            try click(width - 98, chartBottom + 370)
            try await Task.sleep(for: .milliseconds(60))
            try click(width - 215, chartBottom + 370)
            try await Task.sleep(for: .milliseconds(60))
            #expect(openedMap && openedSettings)
        }
        if lang == "zh-Hans" {
            session.selection = 0...1
            await history.clearSavedHistory()
            try await Task.sleep(for: .milliseconds(220))
            #expect(session.selection == nil)
            #expect(session.plot?.report.rows.isEmpty == true)
            try capture("cleared")
            await history.setEnabled(false)
            try await Task.sleep(for: .milliseconds(350))
            try capture("disabled")
            await history.setEnabled(true)
            let epoch = Int64(Date().timeIntervalSince1970) - 60
            let reading = CapacityReading(identity: "startup", name: "Macintosh HD", scope: .container, startup: true,
                                          total: 994_610_155_520, available: 257_850_000_000)
            var minute = HistoryMinuteBucket(startEpoch: epoch)
            minute.capacity = [.init(reading: reading, epoch: epoch, segment: 9)]
            try await db.write(minute, configuration: history.configuration)
            session.metric = .utilization
            session.refresh &+= 1
            for _ in 0..<20 where session.plot?.report.sampleCount != 1 { try await Task.sleep(for: .milliseconds(40)) }
            #expect(session.plot?.report.sampleCount == 1)
            try await Task.sleep(for: .milliseconds(320))
            try capture("first")
        }
    }
}

/// Batch five-minute observations by day to exercise the live retention SQL
/// without constructing a year's worth of unrelated process and I/O records.
private func seedCapacityYear(database: HistoryDatabase, endingAt end: Int64, config: HistoryConfiguration) async throws {
    for day in (1...364).reversed() {
        let start = end - Int64(day * 86400)
        var batch = HistoryMinuteBucket(startEpoch: start + 86400 - 60)
        for interval in 0..<288 {
            let age = Double(day) - Double(interval) / 288
            let free = 290e9 + 0.62e9 * age + 6e9 * sin(age / 4) + (age > 160 ? 32e9 : 0)
            let value = CapacityReading(identity: "startup", name: "Macintosh HD", scope: .container, startup: true,
                                        total: 994_610_155_520, available: Int64(free))
            batch.capacity.append(.init(reading: value, epoch: start + Int64(interval * 300), segment: 7))
        }
        try await database.write(batch, configuration: config)
    }
    let clock = ContinuousClock()
    let begin = clock.now
    let report = try await database.capacityReport(poolID: nil, range: .year)
    let query = begin.duration(to: clock.now)
    let prepare = try await clock.measure { _ = try await CapacityPlot(report: report) }
    let storage = await database.storageInfo(configuration: config)
    let count = report.rows.reduce(0) { $0 + $1.samples }
    print("Capacity year fixture", count, "observations", report.rows.count, "rows, database", storage.databaseBytes,
          "bytes, query", query, "three plots", prepare)
    #expect(count > 104_000)
    #expect((15_000...18_000).contains(report.rows.count))
    #expect(report.rows.first?.samples ?? 0 > 0)
    #expect(report.rows.last?.samples == 1)
    #expect(report.rows.contains { $0.samples == 12 })
    #expect(report.dailyGrowth != nil)
    #expect(report.forecastDays == nil)
}
