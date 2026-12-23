import FindDiskKillerCore
import Foundation
import Observation

enum SpacePerspective: String, CaseIterable, Hashable {
    case overview, projects, files, cleanup, sources
    var title: String {
        switch self {
        case .overview: L10n.text("占用概览")
        case .projects: L10n.text("工程占用")
        case .files: L10n.text("大文件")
        case .cleanup: L10n.text("可清理")
        case .sources: L10n.text("全部来源")
        }
    }
}

extension StorageDirectoryKind {
    var title: String {
        switch self {
        case .folder: L10n.text("目录")
        case .target: L10n.text("构建产物")
        case .dependencies: L10n.text("项目依赖")
        case .swiftBuild: "SwiftPM"
        case .derived: "Xcode"
        case .build: L10n.text("构建产物")
        case .git: "Git"
        case .environment: L10n.text("虚拟环境")
        case .package: L10n.text("安装包与归档")
        case .large: L10n.text("大文件")
        case .media: L10n.text("媒体文件")
        case .diskImage: L10n.text("磁盘映像")
        }
    }
    var symbol: String {
        switch self {
        case .folder: "folder.fill"
        case .target, .swiftBuild, .derived, .build: "hammer.fill"
        case .dependencies: "shippingbox.fill"
        case .git: "point.3.connected.trianglepath.dotted"
        case .environment: "terminal.fill"
        case .package: "archivebox.fill"
        case .large: "doc.fill"
        case .media: "film.fill"
        case .diskImage: "externaldrive.fill"
        }
    }
}

extension StorageProjectTool {
    var product: String {
        switch self {
        case .cargo: "Rust / Cargo"
        case .maven: "Maven"
        case .node: "Node.js"
        case .pods: "CocoaPods"
        case .swift: "SwiftPM"
        case .xcode: "Xcode"
        case .gradle: "Gradle"
        case .cmake: "CMake"
        case .next: "Next.js"
        case .nuxt: "Nuxt"
        case .turbo: "Turborepo"
        case .javascript: "JavaScript"
        case .git: "Git"
        case .python: "Python"
        }
    }
    var artwork: ToolBrand {
        switch self {
        case .cargo: .rust
        case .maven: .maven
        case .node: .node
        case .pods: .cocoapods
        case .swift: .swift
        case .xcode: .xcode
        case .gradle: .gradle
        case .cmake: .cmake
        case .next: .next
        case .nuxt: .nuxt
        case .turbo: .turborepo
        case .javascript: .javascript
        case .git: .git
        case .python: .python
        }
    }
    var purpose: String {
        switch self {
        case .node, .pods: L10n.text("项目依赖")
        case .git: L10n.text("版本历史")
        case .python: L10n.text("虚拟环境")
        default: L10n.text("构建产物")
        }
    }
}

/// Keys are stable across languages. Only system locations selected by the scanner
/// receive a purpose, so a custom folder called Caches is still a workspace.
struct SpaceUsage: Hashable {
    let key: String
    let title: String
    let family: StorageSourceFamily?
    let glyph: InstrumentGlyph
    var tool: StorageProjectTool? = nil

    static func identify(_ item: StorageDirectoryItem, home: String, supplemental: Bool) -> Self {
        if let tool = item.tool {
            return Self(key: tool.rawValue, title: tool.product + " · " + tool.purpose,
                        family: tool == .git ? .workspaces : .developerTools, glyph: item.kind.glyph, tool: tool)
        }
        switch item.coveragePurpose {
        case .testRuns:
            return Self(key: "testRuns", title: L10n.text("运行报告与产物"), family: .developerTools, glyph: .activity)
        case .goBuild, .goModules, .cargoRegistry, .npmStore, .uvStore, .cargoOutput, .playwrightBrowsers:
            let product: String
            switch item.coveragePurpose {
            case .goBuild, .goModules: product = "Go"
            case .cargoRegistry, .cargoOutput: product = "Rust / Cargo"
            case .npmStore: product = "npm"
            case .uvStore: product = "uv"
            default: product = "Playwright"
            }
            let label = (item.coveragePurpose == .goBuild || item.coveragePurpose == .cargoOutput)
                ? L10n.text("构建缓存") : L10n.text("软件包存储")
            return Self(key: "cache-" + product + "-" + (item.coveragePurpose == .goBuild || item.coveragePurpose == .cargoOutput ? "build" : "store"),
                        title: product + " · " + label, family: .developerTools, glyph: .archive)
        case .packageStore:
            return Self(key: "packageStore", title: "pnpm · " + L10n.text("软件包存储"), family: .developerTools, glyph: .package)
        case .tooling:
            return Self(key: "tools", title: L10n.text("开发工具链与扩展"), family: .developerTools, glyph: .chip)
        case .virtualMachine:
            return Self(key: "vm", title: L10n.text("虚拟机数据"), family: .applications, glyph: .monitorFolder)
        case .systemJournal:
            return Self(key: "journal", title: L10n.text("文件系统事件日志"), family: nil, glyph: .history)
        case .systemResources:
            return Self(key: "system", title: L10n.text("系统组件与资源"), family: nil, glyph: .layers)
        case .appSupport:
            return Self(key: "support", title: L10n.text("应用数据"), family: .applications, glyph: .layers)
        case .localData, nil: break
        }
        let root = item.root
        switch root {
        case "/Applications", home + "/Applications":
            return Self(key: "installed", title: L10n.text("已安装的应用"), family: .applications, glyph: .applications)
        case home + "/Library/Caches", home + "/.cache":
            return Self(key: "cache", title: L10n.text("应用缓存"), family: .applications, glyph: .archive)
        case "/Library/Developer", home + "/Library/Developer", home + "/Library/Android", home + "/.rustup", home + "/.gradle", home + "/.local/share/JetBrains":
            return Self(key: "sdk", title: L10n.text("开发环境"), family: .developerTools, glyph: .terminal)
        case home + "/Library/Containers", home + "/Library/Group Containers", home + "/Library/Application Support",
             home + "/Library/Logs", home + "/.local/share":
            return Self(key: "support", title: L10n.text("应用数据"), family: .applications, glyph: .layers)
        case home + "/Downloads":
            return Self(key: "downloads", title: L10n.text("下载内容"), family: nil, glyph: .write)
        case home + "/.Trash":
            return Self(key: "trash", title: L10n.text("废纸篓"), family: nil, glyph: .trash)
        case home + "/Movies", home + "/Music", home + "/Pictures":
            return Self(key: "media", title: L10n.text("媒体文件"), family: nil, glyph: .media)
        case _ where supplemental || item.coveragePurpose == .localData:
            return Self(key: "local", title: L10n.text("其他本地数据"), family: nil, glyph: .drive)
        default: return Self(key: "workspace", title: L10n.text("工作区资料"), family: .workspaces, glyph: .projects)
        }
    }
}

struct SpaceLocation: Hashable {
    var perspective = SpacePerspective.overview
    var volume: String?
    var scope: StorageMapScope = .all
}

struct SpaceNavigation {
    var query = ""
    var descending = true
    var expanded: Set<String> = []
    var anchor: String?
    var unfilteredAnchor: String?
    var sourceOrder: StorageSourceOrder = .defaultOrder
    var period: StoragePeriod = .last
    var growingOnly = false
    var problemsOnly = false
    var cleanupOnly = false
    var focus: String?
    var limit = 100
    var order: [String] = []
}

@MainActor @Observable final class SpaceWorkspace {
    var location = SpaceLocation()
    var lastProjection = SpaceProjection()
    var lastInput: ProjectionInput?
    private var positions: [SpaceLocation: SpaceNavigation] = [:]
    var page: SpaceNavigation {
        get { positions[location] ?? SpaceNavigation() }
        set { positions[location] = newValue }
    }
    func selectCategory(_ scope: StorageMapScope) {
        guard location.scope != scope else { return }
        // File and project breakdowns are drill-downs. Opening another family
        // should always show its tools, even if it has no project data.
        if location.perspective == .files || location.perspective == .projects { location.perspective = .overview }
        location.scope = scope
    }
    var reset = 0
    var selected: [String: StorageCleanupRequest] = [:]
    var outcomes: [String: String] = [:]
    var receipt: [String] = []
    var executing = false
    var selectionBatch: UUID?
    var resultBatch: UUID?
    func validateSelection(batch: UUID?, index: StorageSafeCleanupIndex) {
        if let resultBatch, batch != resultBatch, !executing {
            outcomes.removeAll()
            self.resultBatch = nil
        }
        if batch != selectionBatch {
            selected.removeAll()
            selectionBatch = batch
        } else {
            selected = selected.filter { index.requestsByID[$0.key] == $0.value }
        }
    }
}

struct SpaceSourceSummary: Sendable, Equatable {
    let id: StorageSourceID
    let name: String
    let symbol: String
    let bytes: UInt64
    var detail: String? = nil
    var family: StorageSourceFamily = .developerTools
}

struct SpaceRow: Identifiable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let symbol: String
    let bytes: UInt64
    var item: StorageDirectoryItem?
    var children: [StorageDirectoryItem] = []
    var source: StorageSourceID?
    var request: StorageCleanupRequest?
    var artworkID: StorageSourceID?
    var brand: ToolBrand?
    var applicationIdentifier: String?
    var usage: SpaceUsage?
    var previous = false
    var nested = false
    var kind: StorageDirectoryKind? { item?.kind ?? children.first?.kind }
    var path: String? { item?.path ?? request?.cachePath }
}

extension StorageCleanupRequest {
    var cachePath: String? {
        if case .removePathContents(let path, _, _, _, _) = target { return path }
        return nil
    }
}

struct SpaceProjection: Sendable {
    var rows: [SpaceRow] = []
    var segments: [SpaceRow] = []
    var order: [String] = []
    var count = 0
    var topSize: UInt64 = 0
    var visibleRequests: [StorageCleanupRequest] = []
    var totalBytes: UInt64 = 0
    var canReorder = false

    func selected(_ checked: [String: StorageCleanupRequest]) -> [StorageCleanupRequest] {
        visibleRequests.filter { checked[$0.id] == $0 }
    }

    static func make(location: SpaceLocation, page: SpaceNavigation, reports: [StorageDirectoryReport],
                     fresh: Set<String>, sources: [SpaceSourceSummary], cleanup: StorageSafeCleanupIndex,
                     volumes: [StorageVolumeSnapshot], privacy: Bool, supplementalRoots: Set<String> = []) throws -> Self {
        let query = page.query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ text: String) -> Bool { query.isEmpty || text.localizedStandardContains(query) }
        var result = Self()
        var values: [SpaceRow] = []
        let mode = location.perspective
        let catalog = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        if mode == .overview {
            for source in sources where source.bytes > 0 && location.scope.includes(source.family) && matches(source.name) {
                values.append(SpaceRow(id: "source-" + source.id.rawValue, name: source.name, subtitle: source.detail ?? L10n.text("来源"),
                                       symbol: source.symbol, bytes: source.bytes, source: source.id))
            }
        }
        if mode == .cleanup {
            var identities = Set<StoragePathIdentity>()
            for id in cleanup.requestOrder {
                try Task.checkCancellation()
                guard let request = cleanup.requestsByID[id],
                      case .removePathContents(let path, let identity, let source, _, _) = request.target,
                      identities.insert(identity).inserted else { continue }
                let volume = volumes.filter { VolumePathResolver.contains(path: path, in: $0.mountPath) }
                    .max { $0.mountPath.count < $1.mountPath.count }
                guard location.volume == nil || location.volume == volume?.id else { continue }
                let descriptor = StorageSourceCatalog.descriptor(for: source)
                guard location.scope.includes(catalog[source]?.family ?? descriptor?.family ?? .applications) else { continue }
                let title = catalog[source]?.name ?? descriptor.map { L10n.text($0.title) } ?? source.rawValue
                guard matches(title) || (!privacy && matches(path)) else { continue }
                values.append(SpaceRow(id: "cache-" + id, name: title, subtitle: volume?.name ?? "—",
                                       symbol: descriptor?.symbol ?? "archivebox", bytes: request.displayBytes, request: request, artworkID: source))
            }
        } else if mode != .sources && !privacy {
            let home = StorageReadScope.home.path
            var groups: [SpaceUsage: [StorageDirectoryItem]] = [:]
            for report in reports where location.volume == nil || report.volumeID == location.volume {
                let previous = !fresh.contains(report.root)
                for item in report.items where item.bytes > 0 {
                    try Task.checkCancellation()
                    let usage = SpaceUsage.identify(item, home: home, supplemental: supplementalRoots.contains(report.root))
                    guard location.scope == .all || location.scope.family == usage.family,
                          mode == .overview || (mode == .projects && item.tool != nil) || (mode == .files && item.isFile),
                          matches(usage.title) || matches(item.path) || matches(item.kind.title) else { continue }
                    if mode == .files { values.append(row(item, nested: false, previous: previous)) }
                    else { groups[usage, default: []].append(item) }
                }
            }
            for (usage, children) in groups {
                // Keep old rows available, but include only reconciled bytes in the subtotal.
                let previous = children.allSatisfy { !fresh.contains($0.root) }
                var subtitle = (usage.family?.title ?? L10n.text("仅分析")) + "  ·  " + L10n.format("%d 个位置", children.count)
                if usage.family != nil && children.first?.coveragePurpose != nil { subtitle += "  ·  " + L10n.text("仅分析") }
                values.append(SpaceRow(id: "usage-" + usage.key, name: usage.title, subtitle: subtitle,
                                       symbol: "folder", bytes: children.reduce(0) { $0 + (previous || fresh.contains($1.root) ? $1.bytes : 0) },
                                       children: children, brand: usage.tool?.artwork ?? ToolBrand.cache(children.first?.coveragePurpose),
                                       usage: usage, previous: previous))
            }
        }
        try Task.checkCancellation()
        values.sort {
            if $0.bytes == $1.bytes { return $0.id < $1.id }
            return page.descending ? $0.bytes > $1.bytes : $0.bytes < $1.bytes
        }
        result.topSize = (page.descending ? values.first : values.last)?.bytes ?? 0
        let sorted = values.map(\.id)
        if !page.order.isEmpty {
            let known = Dictionary(uniqueKeysWithValues: page.order.enumerated().map { ($1, $0) })
            values.sort { (known[$0.id] ?? .max) < (known[$1.id] ?? .max) }
        }
        result.order = values.map(\.id)
        result.canReorder = sorted != result.order
        result.totalBytes = values.filter { !$0.previous }.reduce(0) { $0 + $1.bytes }
        result.count = values.count
        for value in values.prefix(page.limit) {
            result.rows.append(value)
            if let request = value.request { result.visibleRequests.append(request) }
            if !value.children.isEmpty && page.expanded.contains(value.id) {
                let children = value.children.sorted {
                    if $0.bytes == $1.bytes { return $0.path < $1.path }
                    return page.descending ? $0.bytes > $1.bytes : $0.bytes < $1.bytes
                }
                result.rows.append(contentsOf: children.map { row($0, nested: true, previous: !fresh.contains($0.root)) })
            }
        }
        result.segments = Array(values.prefix(page.limit).filter { !$0.previous }.sorted { $0.bytes > $1.bytes }.prefix(5))
        return result
    }

    private static func row(_ item: StorageDirectoryItem, nested: Bool, previous: Bool) -> SpaceRow {
        let path = item.path as NSString
        let parent = path.deletingLastPathComponent as NSString
        let title: String
        if item.coveragePurpose?.cacheMarkers != nil {
            let cache = item.coveragePurpose == .playwrightBrowsers ? parent.deletingLastPathComponent as NSString : parent
            title = (cache.deletingLastPathComponent as NSString).lastPathComponent + " · " + path.lastPathComponent
        } else {
            title = (item.coveragePurpose == .testRuns && path.lastPathComponent == "runs") || (nested && item.tool != nil)
                ? parent.lastPathComponent : path.lastPathComponent
        }
        let bundleID = ToolBrand.applicationDataIdentifier(item, home: StorageReadScope.home.path)
        let brand = item.tool?.artwork ?? ToolBrand.cache(item.coveragePurpose) ?? bundleID.flatMap(ToolBrand.application)
        return SpaceRow(id: item.id, name: title, subtitle: item.kind.title, symbol: item.kind.symbol,
                        bytes: item.bytes, item: item, brand: brand, applicationIdentifier: bundleID,
                        previous: previous, nested: nested)
    }
}

struct SpacePreview: Identifiable {
    let id = UUID()
    let batch: UUID
    let requests: [StorageCleanupRequest]
    func valid(for snapshot: UUID?, index: StorageSafeCleanupIndex, ready: Bool) -> Bool {
        ready && snapshot == batch && !requests.isEmpty && requests.allSatisfy {
            $0.cachePath != nil && index.requestsByID[$0.id] == $0
        }
    }
}
