import AppKit
import SwiftUI
import Testing
@testable import FindDiskKillerApp
@testable import FindDiskKillerCore

@Test func incrementalTreeExpansionMatchesFullProjectionAcrossRapidToggles() {
    let index = StorageResourceTreeIndex(nodes: [
        responsivenessNode("a", children: [
            responsivenessNode("a.1", children: [responsivenessNode("a.1.1"), responsivenessNode("a.1.2")]),
            responsivenessNode("a.2")
        ]),
        responsivenessNode("b", children: [responsivenessNode("b.1"), responsivenessNode("b.2")])
    ])
    let states: [Set<String>] = [[], ["a"], ["a", "a.1"], ["a.1"], ["a", "a.1"],
                                 ["b"], ["a", "b"], [], ["a.1"], ["a.1", "b"], []]
    var expansion = Set<String>()
    var rows = index.flatten(expandedIDs: expansion)
    for next in states {
        rows = index.updating(rows, from: expansion, to: next)
        #expect(rows == index.flatten(expandedIDs: next))
        #expect(Set(rows.map(\.id)).count == rows.count)
        expansion = next
    }
}

@Test func incrementalSelectionCountsMatchFullCountsIncludingPendingAndUnknownIDs() {
    let index = StorageResourceTreeIndex(nodes: [
        responsivenessNode("root", children: [
            responsivenessNode("one", selectable: true),
            responsivenessNode("branch", children: [responsivenessNode("two", selectable: true), responsivenessNode("three", selectable: true)])
        ])
    ])
    var selection = Set<String>()
    var counts: [String: Int] = [:]
    for next: Set<String> in [["one"], ["one", "two", "three"], ["two", "three"], ["two", "unknown"], []] {
        counts = index.updatingSelectionCounts(counts, from: selection, to: next)
        #expect(counts == index.selectionCounts(for: next))
        selection = next
    }
}

@Test func workspaceFlatRowsPreserveSearchAndNestedExpansion() {
    let worktree = WorkspaceRepositoryItem(node: responsivenessNode("wt"), path: "/a/wt", name: "wt", branch: nil, kind: .worktree, worktrees: [])
    let repo = WorkspaceRepositoryItem(node: responsivenessNode("repo"), path: "/a/repo", name: "repo", branch: nil, kind: .repository, worktrees: [worktree])
    let group = WorkspaceRepositoryGroup(id: "g", path: "/a", items: [repo])
    func rows(_ groups: Set<String>, _ items: Set<String>, search: Bool = false) -> [WorkspaceVisibleRow] {
        WorkspaceVisibleRow.rows(groups: [group], expandedGroups: groups, expandedItems: items, isSearching: search)
    }
    #expect(rows([], []).count == 1)
    #expect(rows(["g"], []).count == 2)
    let expanded = rows(["g"], ["repo"])
    #expect(expanded.count == 3)
    #expect(expanded.map(\.id) == rows([], [], search: true).map(\.id))
    #expect(rows([], ["repo"]).count == 1)
    #expect(Set(expanded.map(\.id)).count == 3)
    #expect(group.repositoryCount == 1)
    #expect(group.worktreeCount == 1)
}

@MainActor
@Test func pageCacheRetainsHostsEvictsLeastRecentlyUsedAndCancelsObsoleteBuilds() async throws {
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 650))
    let cache = PageHostCache<String>(capacity: 2)
    defer { cache.removeAll() }
    var builds: [String] = []
    func present(_ key: String) {
        cache.present(key, in: container, placeholder: AnyView(Color.clear)) {
            builds.append(key)
            return AnyView(Text(key))
        }
    }
    present("a")
    await drainPageQueue()
    let first = try #require(cache.hosts["a"])
    present("b")
    await drainPageQueue()
    present("a")
    #expect(cache.hosts["a"] === first)
    #expect(container.subviews.count == 1)
    #expect(container.subviews.first === first)
    present("c")
    await drainPageQueue()
    #expect(cache.hosts["b"] == nil)
    #expect(cache.hosts.count == 2)
    present("obsolete")
    present("latest")
    await drainPageQueue()
    #expect(!builds.contains("obsolete"))
    #expect(cache.hosts["latest"] != nil)
    #expect(container.subviews.count == 1)
    present("cancelled")
    cache.removeAll()
    await drainPageQueue()
    #expect(!builds.contains("cancelled"))
    #expect(container.subviews.isEmpty)
}

@MainActor
private func drainPageQueue() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}

private func responsivenessNode(
    _ id: String, children: [StorageResourceNode] = [], selectable: Bool = false
) -> StorageResourceNode {
    StorageResourceNode(
        id: id, kind: children.isEmpty ? .location : .category, title: id, symbol: "folder",
        allocatedBytes: UInt64(4096 + children.count * 4096), risk: .rebuildableCache,
        evidence: .fileSystemAllocated, isProtected: !selectable,
        cleanupTarget: selectable ? .removePathContents(
            path: "/tmp/\(id)", identity: StoragePathIdentity(device: 1, inode: 2), sourceID: .go, rootID: id
        ) : nil,
        children: children
    )
}

@MainActor
@Test(arguments: [100, 1_000, 10_000], [CGFloat(650), CGFloat(1000)])
func resourceTreeBuildsOnlyViewportRowsInProductionComposition(count: Int, width: CGFloat) async {
    // Exercise the actual row, including its nested production layout. A lazy
    // wrapper around an eager group would invoke this formatter for every leaf.
    var formattedRows = Set<String>()
    let leaves = (0..<count).map { responsivenessNode("leaf-\($0)") }
    let root = responsivenessNode("docker.engine-objects", children: leaves)
    let index = StorageResourceTreeIndex(nodes: [root])
    let host = NSHostingView(rootView:
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Color.clear.frame(height: 40)
                StorageCompositionLayout {
                    VStack(alignment: .leading, spacing: 12) {
                        Color.clear.frame(height: 30)
                        StorageResourceTreeView(
                            projection: index,
                            categoryDescription: { id in formattedRows.insert(id); return id },
                            selectedIDs: .constant([])
                        )
                    }
                    Divider()
                    Color.clear.frame(height: 150)
                }
            }
        }
    )
    host.frame = NSRect(x: 0, y: 0, width: width, height: 650)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }
    for _ in 0..<8 {
        host.layoutSubtreeIfNeeded()
        await drainPageQueue()
    }
    #expect(!formattedRows.isEmpty)
    #expect(formattedRows.count < 100)
    print("FDK_UI_PERF production_tree nodes=\(count) width=\(width) formatted_rows=\(formattedRows.count)")
}

@MainActor
@Test func processTableResizesInsideThePageAndKeepsBothAxesUsable() async throws {
    // Use the real table with a fixed, scrollable set of placeholder rows. Avoid
    // sampling the machine or requiring permission to drive the user's desktop.
    let host = NSHostingView(rootView: ProcessTable(
        processes: [], selectedProcessID: nil, pageSize: ProcessTable.appsPageSize,
        hoverCoordinator: ProcessHoverCoordinator(), onSelect: { _ in }, isLoading: true
    ))
    host.sizingOptions = []
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_328, height: 480),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }

    func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }
    func resize(to width: CGFloat) async throws -> NSScrollView {
        window.setContentSize(NSSize(width: width, height: 480))
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            await drainPageQueue()
        }
        let scroll = try #require(scrollView(in: host))
        #expect(abs(scroll.frame.width - width) <= 1)
        return scroll
    }

    let wide = try await resize(to: 1_328)
    #expect(wide.documentVisibleRect.width >= 1_300)
    let narrow = try await resize(to: 656)
    #expect(narrow.hasHorizontalScroller)
    #expect(narrow.hasVerticalScroller)
    let clip = narrow.contentView
    clip.scroll(to: NSPoint(x: 80, y: 160))
    narrow.reflectScrolledClipView(clip)
    await drainPageQueue()
    #expect(clip.bounds.minX > 0)
    let readingPosition = clip.bounds.minY
    #expect(readingPosition > 0)

    let smaller = try await resize(to: 566)
    #expect(smaller.contentView.bounds.minX == 0)
    #expect(abs(smaller.contentView.bounds.minY - readingPosition) <= 1)
    #expect(smaller.hasHorizontalScroller)
    let expanded = try await resize(to: 1_246)
    let document = try #require(expanded.documentView)
    #expect(document.frame.width <= expanded.contentSize.width + 1)
    #expect(expanded.contentView.bounds.minX == 0)
}

@Test func directoryFlatRowsKeepProgramsUnderTheCorrectRuleWhenCollapsed() {
    let rule = DirectoryGuardRule(path: "/tmp/responsiveness")
    let other = DirectoryGuardRule(path: "/tmp/responsiveness-other")
    func program(_ id: String, rule: DirectoryGuardRule) -> DirectoryGuardProgramActivity {
        DirectoryGuardProgramActivity(
            id: id, rule: rule,
            process: VolumeAccessTraceProcessReference(pid: 1, startAbstime: 1, displayName: id),
            eventMatches: [], readEventCount: 1, writeEventCount: 0, readBytes: 42, writeBytes: 0,
            readBytesAreComplete: true, writeBytesAreComplete: true, unexpectedEventCount: 1
        )
    }
    let activities = [
        DirectoryGuardDirectoryActivity(rule: rule, programs: [program("a", rule: rule), program("b", rule: rule)]),
        DirectoryGuardDirectoryActivity(rule: other, programs: [program("a", rule: other)])
    ]
    let full = DirectoryGuardVisibleRow.rows(activities, collapsed: [])
    #expect(full.count == 5)
    #expect(Set(full.map(\.id)).count == 5)
    let collapsed = DirectoryGuardVisibleRow.rows(activities, collapsed: [rule.id])
    #expect(collapsed.map(\.id) == [full[0].id, full[3].id, full[4].id])
    guard case .program(_, let firstIsLast) = full[1], case .program(_, let lastIsLast) = full[2] else {
        Issue.record("Expected program rows")
        return
    }
    #expect(!firstIsLast)
    #expect(lastIsLast)
}

@MainActor
private final class PageLifetimeRecorder {
    var identities: [String: [UUID]] = [:]
    var departures: [String] = []
}

private struct PageLifetimeProbe: View {
    let key: String
    let recorder: PageLifetimeRecorder
    @State private var identity = UUID()
    @State private var text = ""

    var body: some View {
        TextField(key, text: $text)
            .onAppear { recorder.identities[key, default: []].append(identity) }
            .onDisappear { recorder.departures.append(key) }
    }
}

@MainActor
@Test func detachedCachedPagePreservesStateAndReceivesLifecycleCallbacks() async throws {
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 650))
    let window = NSWindow(contentRect: container.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = container
    let cache = PageHostCache<String>(capacity: 2)
    let recorder = PageLifetimeRecorder()
    defer { cache.removeAll(); window.contentView = nil; window.close() }
    func present(_ key: String) async {
        cache.present(key, in: container, placeholder: AnyView(Color.clear)) {
            AnyView(PageLifetimeProbe(key: key, recorder: recorder))
        }
        for _ in 0..<8 {
            await drainPageQueue()
            container.layoutSubtreeIfNeeded()
        }
    }
    await present("a")
    let originalIdentity = try #require(recorder.identities["a"]?.first)
    await present("b")
    #expect(recorder.departures.contains("a"))
    await present("a")
    #expect(recorder.identities["a"]?.count == 2)
    #expect(recorder.identities["a"]?.last == originalIdentity)
    #expect(recorder.departures.contains("b"))
}

@MainActor @Test func pagesWithTheirOwnLoadingStateNeverMountAnEmptyHost() async throws {
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 650))
    let cache = PageHostCache<Int>(capacity: 3)
    defer { cache.removeAll() }
    cache.present(0, in: container, placeholder: nil) { AnyView(Text("0")) }
    await drainPageQueue()
    let current = try #require(cache.hosts[0])
    cache.present(1, in: container, placeholder: nil) { AnyView(Text("1")) }
    cache.present(2, in: container, placeholder: nil) { AnyView(Text("2")) }
    #expect(container.subviews.count == 1)
    #expect(container.subviews.first === current)
    await drainPageQueue()
    #expect(cache.hosts[1] == nil)
    #expect(container.subviews.first === cache.hosts[2])
    #expect(container.subviews.count == 1)
}

@MainActor @Test func fourPageRotationKeepsThreeHostsAndOneMountedPage() async {
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 650))
    let cache = PageHostCache<Int>(capacity: 3)
    defer { cache.removeAll() }
    var placeholders = 0
    func placeholder() -> AnyView { placeholders += 1; return AnyView(Color.clear) }
    for _ in 0..<50 {
        for page in 0..<4 {
            cache.present(page, in: container, placeholder: placeholder()) { AnyView(Text(String(page))) }
            await drainPageQueue()
            let cold = placeholders
            cache.present(page, in: container, placeholder: placeholder()) { AnyView(Text(String(page))) }
            #expect(cold == placeholders)
            #expect(cache.hosts.count <= 3)
            #expect(container.subviews.count == 1)
            #expect(container.subviews.first === cache.hosts[page])
        }
    }
    #expect(placeholders == 200)
}

// Run locally with FDK_UI_BENCHMARK=1. These intervals include worker dispatch
// and the main-actor handoff. They deliberately make no claims about display time.
@MainActor @Test func dashboardProjectionLatency() async {
    guard ProcessInfo.processInfo.environment["FDK_UI_BENCHMARK"] == "1" else { return }
    let rows = (0..<1_000).map { i in
        ActiveAppRow.systemLayer(SystemLayerActivity(
            id: String(i), currentCPUPercent: nil, totalWriteBytes: UInt64(i),
            currentWriteBytesPerSecond: Double((i * 13) % 97), peakWriteBytesPerSecond: nil,
            averageNetworkReceiveBytesPerSecond: nil, averageNetworkSendBytesPerSecond: nil))
    }
    let index = StorageResourceTreeIndex(nodes: [
        responsivenessNode("root", children: (0..<10_000).map { responsivenessNode(String($0)) })
    ])
    let collapsed = index.flatten(expandedIDs: [])
    var sortTimes = [UInt64](), treeTimes = [UInt64]()
    for _ in 0..<100 {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let result = await Task.detached(priority: .userInitiated) {
            ProcessTable.visibleRows(rows, limit: 12, sortKey: .writeCurrent, ascending: false)
        }.value
        let t1 = DispatchTime.now().uptimeNanoseconds
        let expanded = await Task.detached(priority: .userInitiated) {
            index.updating(collapsed, from: [], to: ["root"])
        }.value
        let t2 = DispatchTime.now().uptimeNanoseconds
        #expect(result.count == 12)
        #expect(expanded.count == 10_001)
        sortTimes.append(t1 - t0)
        treeTimes.append(t2 - t1)
    }
    print("FDK_UI_BENCHMARK samples=100 rank_1000_p95_us=\(sortTimes.sorted()[94] / 1000) expand_10000_p95_us=\(treeTimes.sorted()[94] / 1000)")
}

@MainActor @Test func storageNoticesRetainAllReasonsWithoutDisplayingRawErrorsInTheToolbar() {
    let error = String(repeating: "failure ", count: 500)
    let combined = StorageMapNotices(error: error, showingPrevious: true, requiresValidation: true,
                                     skipped: 3, unmapped: 8_192, shared: 4_096)
    #expect(combined.messages.count == 5)
    #expect(combined.messages.first == error)
    #expect(combined.warning)
    #expect(combined.summary == L10n.text("需要核对"))
    let shared = StorageMapNotices(error: nil, showingPrevious: false, requiresValidation: false,
                                   skipped: 0, unmapped: 0, shared: 4_096)
    #expect(!shared.warning)
    #expect(shared.messages.first == combined.messages.last)
    #expect(shared.summary != shared.messages.first)
}

@MainActor @Test(arguments: [CGFloat(512), 640, 743, 744, 819, 820, 950, 1_070, 1_420])
func storageNoticesPreserveDashboardGeometry(width: CGFloat) {
    let quiet = StorageMapNotices(error: nil, showingPrevious: false, requiresValidation: false,
                                  skipped: 0, unmapped: 0, shared: 0)
    let refresh = StorageMapNotices(error: nil, showingPrevious: true, requiresValidation: false,
                                    skipped: 0, unmapped: 0, shared: 0)
    let warning = StorageMapNotices(error: String(repeating: "failure ", count: 200), showingPrevious: true,
                                    requiresValidation: true, skipped: 12, unmapped: 1_024, shared: 8_192)
    func size(_ notices: StorageMapNotices, cleanup: UInt64?, running: Bool) -> CGSize {
        let host = NSHostingView(rootView: VStack(spacing: 14) {
            StorageMapDashboardHeader(analyzedBytes: 123_456, entryCount: 123, volumeCount: 2,
                                      scannedAt: .distantPast, analysisActivity: nil, safeCleanupBytes: cleanup,
                                      isPresentingLiveResults: false, isAnalysisRunning: running, isStopping: false,
                                      canAnalyze: true, startAnalysis: {}, stopAnalysis: {}, openSafeCleanup: {})
            StorageMapStatusBar(checked: 4, total: 6, notices: notices, availableWidth: width, panel: .constant(nil))
        }.frame(width: width))
        return host.fittingSize
    }
    let original = size(quiet, cleanup: 512, running: false)
    #expect(original.height > 100)
    #expect(size(refresh, cleanup: nil, running: true) == original)
    #expect(size(warning, cleanup: nil, running: false) == original)
    #expect(size(quiet, cleanup: 0, running: false) == original)
}

@MainActor @Test func noticeIconFootprintIsIndependentOfMessageAndRetryAvailability() {
    let empty = NSHostingView(rootView: StatusNotice(messages: []))
    let full = NSHostingView(rootView: StatusNotice(messages: [String(repeating: "error ", count: 200)],
                                                   action: .init(title: L10n.text("重试"), perform: {})))
    #expect(empty.fittingSize == CGSize(width: 24, height: 24))
    #expect(full.fittingSize == empty.fittingSize)
}


@Test func instrumentGlyphsAreDistinctAndStayInsideTheDrawingGrid() {
    let bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
    var shapes = [Path]()
    for glyph in InstrumentGlyph.allCases {
        let path = glyph.outline
        let ink = path.strokedPath(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
        #expect(!path.isEmpty)
        #expect(bounds.contains(ink.boundingRect), "\(glyph) stroke clips the drawing grid")
        #expect(!shapes.contains(path), "Duplicated icon for \(glyph)")
        shapes.append(path)
    }
    #expect(Set(AppSection.allCases.map(\.navigationIcon)).count == AppSection.allCases.count)
    #expect(Set(StorageInspectorTab.allCases.map(\.glyph)).count == StorageInspectorTab.allCases.count)
    #expect(InstrumentInk.rank(5) == InstrumentInk.mutedMeter)
}

@MainActor @Test func instrumentColorsPreserveLegibilityInBothAppearances() {
    func luminance(_ color: Color, dark: Bool) -> Double {
        var values = EnvironmentValues()
        values.colorScheme = dark ? .dark : .light
        let rgb = color.resolve(in: values)
        return 0.2126 * Double(rgb.linearRed) + 0.7152 * Double(rgb.linearGreen) + 0.0722 * Double(rgb.linearBlue)
    }
    for dark in [false, true] {
        func contrast(_ ink: Color, _ background: Color) -> Double {
            let foreground = luminance(ink, dark: dark)
            let paper = luminance(background, dark: dark)
            return (max(foreground, paper) + 0.05) / (min(foreground, paper) + 0.05)
        }
        for ink in [InstrumentInk.secondary, InstrumentInk.strong, InstrumentInk.accent,
                    InstrumentInk.caution, InstrumentInk.positive] {
            #expect(contrast(ink, InstrumentInk.surface) >= 4.5)
            #expect(contrast(ink, InstrumentInk.canvas) >= 4.5)
        }
        #expect(contrast(InstrumentInk.onPrimary, InstrumentInk.primaryButton) >= 4.5)
        #expect(contrast(InstrumentInk.accent, InstrumentInk.selection) >= 4.5)
        #expect(contrast(InstrumentInk.meter, InstrumentInk.track) >= 3)
        let ramp = InstrumentInk.ranks.map { luminance($0, dark: dark) }
        #expect(zip(ramp, ramp.dropFirst()).allSatisfy { dark ? $0 > $1 : $0 < $1 })
    }
}

@Test func storageScanDoesNotPresentStaleOrDuplicatedTotals() {
    let baseline = StorageScanReading(bytes: 400, entries: 200)
    let extra = StorageScanReading(bytes: 30, entries: 8)
    func reading(_ scan: StorageScanProgress?) -> StorageScanReading {
        .resolve(scan: scan, baseline: baseline, supplemental: extra)
    }
    #expect(reading(.init(phase: .discovering)) == StorageScanReading(bytes: nil, entries: nil))
    #expect(reading(.init(phase: .measuring, processedEntryCount: 2, processedBytes: 4))
        == StorageScanReading(bytes: 4, entries: 2))
    #expect(reading(.init(phase: .finished)) == StorageScanReading(bytes: 0, entries: 0))
    #expect(reading(nil) == StorageScanReading(bytes: 430, entries: 208))

    var meter = DirectoryScanMeter()
    meter.record("a", entries: 8_192, bytes: 42)
    meter.record("b", entries: 3, bytes: 25)
    meter.record("a", entries: 9_000, bytes: 50)
    meter.record("a", entries: 8_192, bytes: 42)
    meter.record("b", entries: 3, bytes: 25)
    #expect(meter.entries == 9_003)
    #expect(meter.bytes == 75)
}

@MainActor @Test func instrumentArtworkCanBeDecodedFromTheAppResources() async throws {
    let illustrations = InstrumentGlyph.allCases.compactMap(\.artwork)
    let layers = ["history", "search-drive", "lens", "stop", "inbox-back", "inbox-front", "inbox-page"]
    for name in Set(illustrations + layers).sorted() {
        let asset = ToolArtwork.entry("fdk-" + name)
        await asset.load()
        let image = try #require(asset.image, "Missing artwork: \(name)")
        #expect(image.width >= 32 && image.height >= 32)
    }
}
