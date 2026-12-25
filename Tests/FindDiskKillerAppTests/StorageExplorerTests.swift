@testable import FindDiskKillerCore
import Foundation
import SwiftUI
import Testing
@testable import FindDiskKillerApp

struct StorageExplorerTests {
    private func request(_ id: String, _ path: String, _ inode: UInt64) -> StorageCleanupRequest {
        StorageCleanupRequest(id: id, title: id, displayBytes: 8192,
            target: .removePathContents(path: path, identity: .init(device: 12, inode: inode), sourceID: .npm, rootID: id))
    }

    private func index(_ requests: [StorageCleanupRequest]) -> StorageSafeCleanupIndex {
        .init(groups: [.init(sourceID: .npm, title: "npm", family: .developerTools, symbol: "shippingbox", requests: requests)])
    }

    @Test func finderRequiresAnExistingLocalFileOrDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "file")
        let link = root.appending(path: "alias")
        try Data().write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(StorageFinderTarget.supported(root.path))
        #expect(StorageFinderTarget.supported(file.path))
        #expect(!StorageFinderTarget.supported(link.path))
        #expect(!StorageFinderTarget.supported("/"))
        #expect(!StorageFinderTarget.supported("relative"))
        try FileManager.default.removeItem(at: file)
        #expect(!StorageFinderTarget.supported(file.path))
    }

    @Test func xcodeResultsRequireBundleMetadataWithoutAProjectNamingConvention() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for name in ["actual.xcresult", "empty.xcresult"] {
            let bundle = root.appending(path: name)
            try fm.createDirectory(at: bundle.appending(path: "Data"), withIntermediateDirectories: true)
            let fields: [String: Any] = ["rootId": name == "actual.xcresult" ? "sample" : "", "version": ["major": 3]]
            try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0).write(to: bundle.appending(path: "Info.plist"))
        }
        var index = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let report = try #require(try index.scan(root: root, volumeID: "volume"))
        let runs = report.items.filter { $0.coveragePurpose == .testRuns }
        #expect(runs.count == 1)
        #expect(runs.first?.path.hasSuffix("/actual.xcresult") == true)
    }

    @Test func primaryCategoriesReconcileAcrossToolsAndVolumesWithoutDoubleCounting() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        var ledger = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let reports = try ["one", "two"].map { name in
            let root = base.appending(path: name)
            for path in ["fake/target/notes", "p/Cargo.toml", "p/target/.rustc_info.json", "p/target/output"] {
                let file = root.appending(path: path)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 3, count: 8_192).write(to: file)
            }
            return try #require(try ledger.scan(root: root, volumeID: name))
        }
        let sources = [SpaceSourceSummary(id: .codex, name: "Codex", symbol: "", bytes: 42, family: .aiTools),
                       SpaceSourceSummary(id: .docker, name: "Docker", symbol: "", bytes: 71, family: .containers)]
        func project(_ scope: StorageMapScope, fresh: Set<String>? = nil, volume: String? = nil, expanded: Bool = false) throws -> SpaceProjection {
            var page = SpaceNavigation()
            if expanded { page.expanded = ["usage-cargo"] }
            return try SpaceProjection.make(location: .init(volume: volume, scope: scope), page: page, reports: reports,
                fresh: fresh ?? Set(reports.map(\.root)), sources: sources, cleanup: .empty, volumes: [], privacy: false)
        }
        #expect(StorageMapScope.allCases == [.all, .applications, .developerTools, .containers, .aiTools, .workspaces])
        let total = try project(.all)
        let byFamily = try StorageMapScope.allCases.dropFirst().map { try project($0).totalBytes }
        #expect(total.totalBytes == byFamily.reduce(0, +))
        #expect(total.totalBytes == reports.reduce(UInt64(113)) { $0 + $1.bytes })
        #expect(try project(.aiTools).rows.map(\.source) == [.codex])
        #expect(try project(.containers).rows.map(\.source) == [.docker])
        #expect(try project(.workspaces).rows.allSatisfy { $0.usage?.tool == nil })
        let development = try project(.developerTools, expanded: true)
        #expect(development.count == 1 && development.rows.count == 3)
        #expect(development.rows[0].usage?.tool == .cargo)
        #expect(development.rows[0].children.count == 2)
        #expect(development.rows.allSatisfy { $0.request == nil && $0.name != "target" })
        #expect(development.totalBytes == development.rows.dropFirst().reduce(UInt64(0)) { $0 + $1.bytes })
        let partial = try project(.developerTools, fresh: [reports[0].root], expanded: true)
        #expect(partial.rows.filter(\.previous).count == 1)
        #expect(partial.totalBytes == (try project(.developerTools, volume: "one")).totalBytes)
    }

    @Test func buildCacheMarkersAreIndependentOfRunNamesAndNeverEligibleForCleanup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let base = root.appending(path: "arbitrary/projects/sample/cache")
        for path in ["go-build/00", "go-build/ff", "npm/_cacache/content-v2", "cargo-home/registry/index"] {
            try fm.createDirectory(at: base.appending(path: path), withIntermediateDirectories: true)
        }
        #expect(StorageCoveragePlan.discover(base: root).isEmpty)
        try Data("test".utf8).write(to: base.appending(path: "go-build/README"))
        try fm.createDirectory(at: base.appending(path: "npm/_cacache/index-v5"), withIntermediateDirectories: true)
        let plan = StorageCoveragePlan.discover(base: root)
        #expect(plan.map(\.purpose) == [.goBuild, .npmStore])
        var index = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let result = try #require(try index.scan(root: plan[0].url, volumeID: "volume", purpose: plan[0].purpose))
        #expect(result.items.count == 1)
        #expect(result.items.first?.markers == ["README", "00/", "ff/"])
        #expect(result.items.first?.coveragePurpose != .testRuns)
    }

    @Test func knownHiddenEnvironmentsNeedCorroborationAndRemainReadOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        func make(_ relative: String) throws {
            let dir = root.appending(path: relative)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 3, count: 8192).write(to: dir.appending(path: "sample"))
        }
        for path in [".ordinary", ".ssh", ".example-test-tmp", ".example-dev", ".example-dev-backups", ".sample-dev",
                     ".example-dev-cache/cache", ".pnpm-store/v10", ".example-test-tmp/target"] { try make(path) }
        #expect(StorageCoveragePlan.discover(base: root).isEmpty)
        let symbolic = root.appending(path: ".example-dev-cache/build-cache")
        try fm.createSymbolicLink(at: symbolic, withDestinationURL: root.appending(path: ".ordinary"))
        #expect(StorageCoveragePlan.discover(base: root).isEmpty)
        try fm.removeItem(at: symbolic)
        try make(".example-dev-cache/build-cache")
        try make(".pnpm-store/v10/files")
        #expect(StorageCoveragePlan.discover(base: root).map(\.purpose) == [.packageStore])
        let prefix = "unrelated/projects/macos/runs/2026-04-10/"
        try make(prefix + "one/reports")
        try make(prefix + "not-a-run/reports")
        let marker = root.appending(path: prefix + "one/run-finished.txt")
        try Data("arbitrary".utf8).write(to: marker)
        #expect(StorageCoveragePlan.discover(base: root).map(\.purpose) == [.packageStore])
        try Data("finished=2026-04-10T07:30:00Z\nexit=0\n".utf8).write(to: marker)
        try fm.createSymbolicLink(at: root.appending(path: prefix + "not-a-run/run-finished.txt"), withDestinationURL: marker)
        let plan = StorageCoveragePlan.discover(base: root)
        #expect(plan.map(\.purpose) == [.packageStore, .localData])
        var index = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let reports = try plan.compactMap { try index.scan(root: $0.url, volumeID: "volume", purpose: $0.purpose) }
        let projection = try SpaceProjection.make(location: .init(scope: .developerTools), page: .init(), reports: reports,
            fresh: Set(reports.map(\.root)), sources: [], cleanup: .empty, volumes: [], privacy: false)
        #expect(projection.count == 2)
        #expect(projection.rows.allSatisfy { $0.request == nil && $0.usage?.tool == nil })
        #expect(projection.totalBytes < reports.reduce(UInt64(0)) { $0 + $1.bytes })
        #expect(projection.rows.first { $0.usage?.key == "testRuns" }?.children.first?.count == 4)
        #expect(projection.rows.first { $0.usage?.key == "testRuns" }?.children.allSatisfy { $0.tool == nil } == true)
        #expect(projection.visibleRequests.isEmpty)
    }

    @Test func packageAndJournalRequireMarkersAndOnlyASelectedDiskIsInspected() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let package = base.appending(path: "VirtualMachines/one.utm")
        let journal = base.appending(path: ".fseventsd")
        for item in [package.appending(path: "Data"), journal] {
            try fm.createDirectory(at: item, withIntermediateDirectories: true)
        }
        #expect(StorageCoveragePlan.discover(base: base, volumeRoot: true).isEmpty)
        try Data([1]).write(to: journal.appending(path: "fseventsd-uuid"))
        try Data([1]).write(to: package.appending(path: "config.plist"))
        try Data(repeating: 9, count: 1024 * 64).write(to: package.appending(path: "Data/system.img"))
        let volume = StorageVolumeSnapshot(id: "sample", name: "sample", mountPath: base.path, totalCapacity: 1024, availableCapacity: 512, sourceUsages: [])
        let home = base.appending(path: "empty")
        let automatic = StorageCoveragePlan.automatic(home: home, volumes: [volume], selected: [])
        #expect(!automatic.contains { $0.url.path.hasPrefix(base.path + "/VirtualMachines") })
        let selected = StorageCoveragePlan.automatic(home: home, volumes: [volume], selected: [package])
        #expect(selected.contains { $0.purpose == .systemJournal })
        #expect(selected.contains { $0.purpose == .virtualMachine })
        #expect(StorageCoveragePlan.discover(base: base).map(\.purpose) == [.virtualMachine])
        var index = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let measured = try #require(try index.scan(root: package, volumeID: volume.id, purpose: .virtualMachine))
        let parent = try #require(try index.scan(root: package.deletingLastPathComponent(), volumeID: volume.id, purpose: .localData))
        #expect(measured.bytes >= 65536 && parent.bytes == 0)
        #expect(measured.items.count == 1 && measured.items.first?.coveragePurpose == .virtualMachine)
    }

    @Test func supplementalScopeExcludesOtherRootsHiddenCloudAndSymlinks() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        defer { try? manager.removeItem(at: root) }
        for path in ["System", "Library", "Volumes", "CloudStorage", ".hidden", "iCloud Drive", "Time.backupbundle", "selected", "other"] {
            try manager.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
        }
        try manager.createSymbolicLink(at: root.appending(path: "alias"), withDestinationURL: root.appending(path: "other"))
        let roots = try StorageExplorerModel.remainingRoots(base: root, measured: [root.appending(path: "selected").path])
        #expect(roots.map(\.lastPathComponent) == ["other"])
    }

    @Test func cleanupPreservesProviderArtworkAndExcludesOtherFamilies() throws {
        let requests = index([request("npm", "/disk/cache", 4)])
        func projection(_ scope: StorageMapScope) throws -> SpaceProjection {
            try SpaceProjection.make(location: .init(perspective: .cleanup, scope: scope), page: .init(), reports: [],
                                     fresh: [], sources: [], cleanup: requests, volumes: [], privacy: false)
        }
        let row = try #require(try projection(.developerTools).rows.first)
        #expect(row.artworkID == .npm && row.source == nil && row.request != nil)
        #expect(try projection(.aiTools).rows.isEmpty)
    }

    @Test func previewNeverIncludesFilteredPagedOrSubstitutedTargets() throws {
        let a = request("a", "/disk/cache-a", 4), b = request("b", "/disk/cache-b", 5)
        let duplicate = request("copy", "/disk/cache-copy", 4)
        let other = request("other", "/external/cache-a", 9)
        let all = index([a, b, duplicate, other])
        let volumes = [StorageVolumeSnapshot(id: "disk", name: "disk", mountPath: "/disk", totalCapacity: 100, availableCapacity: 50, sourceUsages: [])]
        let volumeIndex = StorageSafeCleanupIndex(groups: all.groups, volumes: volumes)
        #expect(volumeIndex.bytesByVolume["disk"]?[.npm] == 16_384)
        var page = SpaceNavigation()
        func visible() throws -> [StorageCleanupRequest] {
            let projection = try SpaceProjection.make(location: .init(perspective: .cleanup, volume: "disk"),
                page: page, reports: [], fresh: [], sources: [], cleanup: all, volumes: volumes, privacy: false)
            return projection.selected(all.requestsByID)
        }
        #expect(try visible() == [a, b])
        page.limit = 1
        #expect(try visible() == [a])
        page.query = "cache-b"
        #expect(try visible() == [b])
        let batch = UUID()
        let preview = SpacePreview(batch: batch, requests: try visible())
        #expect(preview.valid(for: batch, index: all, ready: true))
        #expect(!preview.valid(for: UUID(), index: all, ready: true))
        #expect(!preview.valid(for: batch, index: all, ready: false))
        #expect(!preview.valid(for: batch, index: index([a, request("b", "/disk/cache-b", 55)]), ready: true))
    }

    @MainActor @Test func perVolumeWorkspaceRestoresPositionAndRejectsRemovedTargets() {
        let state = SpaceWorkspace()
        state.location.perspective = .projects
        state.selectCategory(.containers)
        #expect(state.location == SpaceLocation(scope: .containers))
        state.selectCategory(.all)
        state.page.query = "cached"
        state.page.expanded = ["project"]
        state.page.anchor = "anchor"
        state.page.focus = "focus"
        state.location.volume = "disk"
        #expect(state.page.query.isEmpty && state.page.focus == nil)
        state.page.query = "local"
        state.location.perspective = .projects
        #expect(state.page.expanded.isEmpty)
        state.location.perspective = .overview
        #expect(state.page.query == "local")
        state.location.volume = nil
        #expect(state.page.query == "cached" && state.page.anchor == "anchor" && state.page.expanded == ["project"] && state.page.focus == "focus")
        let a = request("a", "/disk/cache-a", 4), batch = UUID()
        state.validateSelection(batch: batch, index: index([a]))
        #expect(state.selected.isEmpty)
        state.selected[a.id] = a
        state.validateSelection(batch: batch, index: index([request("a", "/disk/cache-a", 7)]))
        #expect(state.selected.isEmpty)
        state.selected[a.id] = a
        state.validateSelection(batch: UUID(), index: index([a]))
        #expect(state.selected.isEmpty)
    }

    @Test func backgroundRefreshPreservesOrderUntilRequested() throws {
        let inputs = [SpaceSourceSummary(id: .npm, name: "npm", symbol: "", bytes: 42),
                      SpaceSourceSummary(id: .go, name: "go", symbol: "", bytes: 100)]
        var page = SpaceNavigation()
        func make() throws -> SpaceProjection {
            try SpaceProjection.make(location: .init(), page: page, reports: [], fresh: [], sources: inputs,
                                     cleanup: .empty, volumes: [], privacy: false)
        }
        page.order = ["source-npm", "source-go"]
        #expect(try make().rows.first?.source == .npm)
        #expect(try make().canReorder)
        page.order = []
        #expect(try make().rows.first?.source == .go)
        #expect(try !make().canReorder)
    }
}

/// Exercise the production preflight and directory recreation without touching the user's Trash.
private final class FixtureTrash: FileManager, @unchecked Sendable {
    let source: URL
    let trash: URL
    init(source: URL, trash: URL) {
        self.source = source
        self.trash = trash
        super.init()
    }
    override func trashItem(at url: URL, resultingItemURL outResultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        guard url.standardizedFileURL.path == source.path else { throw CocoaError(.fileWriteNoPermission) }
        try moveItem(at: source, to: trash)
        outResultingURL?.pointee = trash as NSURL
    }
}

@Test func verifiedCacheMovesAndRestoresWithinFixtureOnly() async throws {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
    let cache = home.appending(path: ".codex/cache", directoryHint: .isDirectory)
    let trash = home.appending(path: "trash", directoryHint: .isDirectory)
    let fm = FileManager.default
    try fm.createDirectory(at: cache, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: home) }
    try Data([1]).write(to: home.appending(path: ".codex/state_5.sqlite"))
    let data = Data(repeating: 3, count: 8192)
    let file = cache.appending(path: "payload")
    try data.write(to: file)
    let scan = try await StorageAnalyzer(configuration: .init(homeDirectory: home, environment: [:],
        repositorySearchRoots: [], providerInventoryEnabled: false)).scan()
    let request = try #require(StorageSafeCleanupIndex(snapshot: scan).groups.first?.requests.first)
    let executor = StorageResourceCleanupExecutor(fileManager: FixtureTrash(source: cache, trash: trash))
    let open = try FileHandle(forWritingTo: file)
    let busy = await executor.execute([request])
    try open.close()
    #expect(busy.failedCount == 1 && fm.fileExists(atPath: file.path))
    let success = await executor.execute([request])
    try #require(success.succeededCount == 1)
    #expect(try fm.contentsOfDirectory(atPath: cache.path).isEmpty)
    #expect(try Data(contentsOf: trash.appending(path: "payload")) == data)
    #expect(await executor.execute([request]).failedCount == 1)
    try fm.moveItem(at: trash.appending(path: "payload"), to: file)
    #expect(try Data(contentsOf: file) == data)
}


@Test func toolBrandCoverageUsesVerifiedIdentity() throws {
    let nonBrand: Set<StorageSourceID> = [.mobileBackup, .folders, .toolCaches, .simulators]
    for descriptor in StorageSourceCatalog.descriptors where !nonBrand.contains(descriptor.id) {
        #expect(ToolBrand.source(descriptor.id) != nil, "Missing artwork for \(descriptor.title)")
    }
    let providers = AgentStorageProvider.allCases
    #expect(Set(providers.map(ToolBrand.provider)).count == providers.count)
    for provider in providers {
        #expect(ToolBrand.source(provider.storageSourceID) == ToolBrand.provider(provider))
    }
    #expect(ToolBrand.provider(.pi) == .pi)
    #expect(ToolBrand.provider(.gemini) == .gemini)
    #expect(ToolBrand.provider(.antigravity) == .antigravity)
    #expect(StorageSourceID.antigravity.agentStorageProvider == .antigravity)
    #expect(ToolBrand.provider(.openCode) == .openCode)
    #expect(ToolBrand.cache(.playwrightBrowsers) == .playwright)
    #expect(ToolBrand.cache(.packageStore) == .pnpm)
    #expect(ToolBrand.cache(.testRuns) == nil)
    #expect(Set(StorageProjectTool.allCases.map(\.artwork)).count == StorageProjectTool.allCases.count)
    func bundleID(_ root: String) -> String? {
        ToolBrand.applicationDataIdentifier(.init(path: root + "/com.tencent.xinWeChat", kind: .folder,
                                                 volumeID: "volume", root: root, isFile: false), home: "/home")
    }
    #expect(bundleID("/home/Downloads") == nil)
    #expect(bundleID("/home/Library/Containers").flatMap(ToolBrand.application) == .wechat)
    #expect(ToolBrand.application("com.tencent.xinWeChat.extra") == nil)
}

@MainActor @Test func toolBrandResourcesDecodeAndRenderForBothAppearances() async throws {
    for dark in [false, true] {
        for brand in ToolBrand.allCases {
            let name = brand.resource(dark: dark)
            let asset = ToolArtwork.entry(name)
            await asset.load()
            let image = try #require(asset.image, "Missing \(name).png")
            #expect(image.width >= 96 && image.height >= 64)
            #expect(ToolArtwork.entry(name).image === image)
            // Some SVG masks produce a valid but transparent PNG. Check actual ink coverage.
            let side = 48
            let mask = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                              bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
            mask.setFillColor(gray: 0, alpha: 1)
            mask.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let frame = CGRect(x: 0, y: 0, width: side, height: side)
            mask.clip(to: frame, mask: image)
            mask.setFillColor(gray: 1, alpha: 1)
            mask.fill(frame)
            let data = try #require(mask.data)
            let pixels = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: side * side)
            #expect(pixels.filter { $0 > 100 }.count > 40, "Empty artwork: \(name)")
        }
        guard let output = ProcessInfo.processInfo.environment["FDK_BRAND_RENDER_DIR"] else { continue }
        let marks = ToolBrand.allCases
        let content = VStack(spacing: 18) {
            ForEach(Array(stride(from: 0, to: marks.count, by: 6)), id: \.self) { start in
                HStack(spacing: 10) {
                    ForEach(Array(marks.dropFirst(start).prefix(6)), id: \.self) { brand in
                        VStack(spacing: 6) {
                            HStack(spacing: 10) {
                                ToolBrandIcon(brand: brand, size: 36)
                                ToolBrandIcon(brand: brand, size: 18)
                            }
                            Text(verbatim: brand.rawValue).font(.system(size: 10))
                        }.frame(width: 108)
                    }
                }
            }
        }.padding(24).background(dark ? Color(white: 0.13) : Color.white)
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: output).appending(path: dark ? "brands-dark.png" : "brands-light.png"))
    }
}
