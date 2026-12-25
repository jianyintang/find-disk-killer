import FindDiskKillerCore
import Foundation
import Observation

/// Additional roots are discovered off the main thread. No entry here can produce a
/// cleanup request. Only inspect the home folder and local volumes already in scope.
struct StorageCoveragePlan {
    typealias Root = (url: URL, purpose: StorageCoveragePurpose)

    static func discover(base: URL, volumeRoot: Bool = false) -> [Root] {
        var parent = stat()
        guard lstat(base.path, &parent) == 0, parent.st_mode & S_IFMT == S_IFDIR,
              (try? base.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true,
              let names = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return [] }
        // Verify each component, including intermediate directories. Do not follow
        // symlinks, traverse mounted children or inspect a different user's roots.
        func directory(_ relative: String) -> URL? {
            var url = base
            for component in relative.split(separator: "/") {
                url.append(path: String(component))
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_uid == getuid(),
                      info.st_dev == parent.st_dev, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            }
            return url
        }
        func marker(_ parentURL: URL, _ name: String) -> Bool {
            var info = stat()
            return lstat(parentURL.appending(path: name).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
                && info.st_dev == parent.st_dev
        }
        var result: [Root] = []
        if volumeRoot, let journal = directory(".fseventsd"), marker(journal, "fseventsd-uuid") {
            result.append((journal, .systemJournal))
        }
        for container in ["VirtualMachines", "Virtual Machines.localized", "Virtual Machines", "Parallels"] {
            guard let root = directory(container),
                  let packages = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { continue }
            for name in packages.sorted() where !name.hasPrefix(".") {
                let relative = container + "/" + name
                guard let package = directory(relative) else { continue }
                switch package.pathExtension.lowercased() {
                case "utm" where marker(package, "config.plist") && directory(relative + "/Data") != nil,
                     "pvm" where marker(package, "config.pvs"),
                     "vmwarevm" where marker(package, package.deletingPathExtension().lastPathComponent + ".vmx"):
                    result.append((package, .virtualMachine))
                default: break
                }
            }
        }
        if let store = directory(".pnpm-store"),
           let versions = try? FileManager.default.contentsOfDirectory(atPath: store.path),
           versions.contains(where: { version in
               version.first == "v" && version.count > 1 && version.dropFirst().allSatisfy(\.isNumber)
                   && directory(".pnpm-store/" + version + "/files") != nil
           }) {
            result.append((store, .packageStore))
        }
        // Some build runners put per-project caches beside runs. Classify each
        // subtree from the tool's own layout and never inherit identity from a sibling.
        func toolCaches(_ relative: String) {
            guard let cache = directory(relative),
                  let children = try? FileManager.default.contentsOfDirectory(atPath: cache.path) else { return }
            for name in children.sorted() where !name.hasPrefix(".") && !Task.isCancelled {
                let path = relative + "/" + name
                guard let folder = directory(path) else { continue }
                let purpose: StorageCoveragePurpose
                switch name {
                case "go-build": purpose = .goBuild
                case "go-mod": purpose = .goModules
                case "cargo-home": purpose = .cargoRegistry
                case "npm": purpose = .npmStore
                case "uv": purpose = .uvStore
                case "cargo-target": purpose = .cargoOutput
                case "playwright":
                    guard directory(path + "/.links") != nil,
                          let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
                    for browser in files.sorted() where !browser.hasPrefix(".") {
                        if let bundle = directory(path + "/" + browser), marker(bundle, "INSTALLATION_COMPLETE") {
                            result.append((bundle, .playwrightBrowsers))
                        }
                    }
                    continue
                case "pnpm-store":
                    if let versions = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
                       versions.contains(where: { version in
                           version.first == "v" && version.count > 1 && version.dropFirst().allSatisfy(\.isNumber)
                               && directory(path + "/" + version + "/files") != nil
                       }) { result.append((folder, .packageStore)) }
                    continue
                default: continue
                }
                if let markers = purpose.cacheMarkers, markers.allSatisfy({ entry in
                    entry.hasSuffix("/") ? directory(path + "/" + entry) != nil : marker(folder, entry)
                }) { result.append((folder, purpose)) }
            }
        }
        // A name is only a discovery hint. Attribute individual runs in the index,
        // never the surrounding workspace, cache, backups or sibling directories.
        func runs(_ relative: String) {
            guard let root = directory(relative), let days = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
            for day in days.sorted().reversed() where StorageRunEvidence.isDay(day) {
                guard !Task.isCancelled, let folder = directory(relative + "/" + day),
                      let batches = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
                for batch in batches where !batch.hasPrefix(".") {
                    guard !Task.isCancelled else { return }
                    if let url = directory(relative + "/" + day + "/" + batch),
                       StorageRunEvidence.hasReceipt(url.path, device: parent.st_dev) {
                        result.append((root, .localData))
                        return
                    }
                }
            }
        }
        // Only probe known layout components, never enumerate unrelated hidden trees.
        for name in names.sorted() where !Task.isCancelled {
            guard !["Library", "CloudStorage", "Mobile Documents", ".Trash", ".Trashes"].contains(name) else { continue }
            if name == "runs" { runs(name) }
            if !name.hasPrefix(".") { runs(name + "/runs") }
            let relative = name == "projects" ? name : name + "/projects"
            guard let projects = directory(relative),
                  let children = try? FileManager.default.contentsOfDirectory(atPath: projects.path) else { continue }
            for child in children.sorted() where !child.hasPrefix(".") && !Task.isCancelled {
                let project = relative + "/" + child
                runs(project + "/runs")
                toolCaches(project + "/cache")
            }
        }
        return result
    }

    static func automatic(home: URL, volumes: [StorageVolumeSnapshot], selected: [URL]) -> [Root] {
        var result: [Root] = []
        let locations: [(StorageCoveragePurpose, [String])] = [
            (.tooling, ["/opt/homebrew", "/opt/local", "/usr/local", "/Library/Frameworks"]),
            (.systemResources, ["/System/Library/AssetsV2", "/System/Library/Frameworks",
                                "/System/Library/PrivateFrameworks", "/System/Applications"]),
            (.appSupport, ["/Library/Application Support", "/Library/Logs", "/Library/Caches"])
        ]
        for (purpose, paths) in locations {
            for path in paths { result.append((URL(fileURLWithPath: path, isDirectory: true), purpose)) }
        }
        for relative in ["Library/WebKit", "Library/HTTPStorages", "Library/Saved Application State"] {
            result.append((home.appending(path: relative), .appSupport))
        }
        for relative in [".nvm/versions/node", ".vscode/extensions", ".vscode-insiders/extensions", ".cursor/extensions",
                         ".sdkman/candidates", ".pyenv/versions", ".rbenv/versions", ".local/share/mise/installs"] {
            result.append((home.appending(path: relative), .tooling))
        }
        result += discover(base: home)
        for volume in volumes where volume.mountPath != "/" {
            guard !volume.sourceUsages.isEmpty || selected.contains(where: {
                VolumePathResolver.contains(path: $0.path, in: volume.mountPath)
            }) else { continue }
            result += discover(base: URL(fileURLWithPath: volume.mountPath, isDirectory: true), volumeRoot: true)
        }
        return result
    }
}

private struct StorageDirectoryCache: Codable, Sendable {
    let version: Int
    let home: String
    let batch: UUID
    let roots: [StorageFolder]
    let reports: [StorageDirectoryReport]
}

/// Directory workers publish cumulative readings. A late reading from one
/// device must never replay a previous increment or regress the other device.
struct DirectoryScanMeter {
    private var roots: [String: (Int, UInt64)] = [:]
    private(set) var entries = 0
    private(set) var bytes: UInt64 = 0

    mutating func record(_ root: String, entries: Int, bytes: UInt64) {
        let old = roots[root] ?? (0, 0)
        guard entries >= old.0, bytes >= old.1 else { return }
        roots[root] = (entries, bytes)
        self.entries += entries - old.0
        self.bytes += bytes - old.1
    }
}

@MainActor @Observable final class StorageExplorerModel {
    let workspace = SpaceWorkspace()
    private(set) var pending: [StorageDirectoryReport] = []
    private(set) var reports: [StorageDirectoryReport] = []
    private(set) var batch: UUID?
    private(set) var currentRoot: String?
    private(set) var meter = DirectoryScanMeter()
    var entries: Int { meter.entries }
    private(set) var failures = 0
    private(set) var measuring = Set<String>()
    @ObservationIgnored private var finished = Set<String>()
    private(set) var running = false
    private(set) var interrupted = false
    private(set) var revision = 0
    private(set) var initialVolumes: [StorageVolumeSnapshot] = []
    var forceNext = false
    @ObservationIgnored private var session: StorageAnalysisSession?
    @ObservationIgnored private var cache: URL?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var previous: [StorageDirectoryReport] = []
    @ObservationIgnored private var completedRoots: [StorageFolder] = []
    @ObservationIgnored private var indices = [dev_t: StorageDirectoryIndex]()
    @ObservationIgnored private var expandedRoots: [(StorageFolder, StorageCoveragePurpose)] = []
    private(set) var canExtend = false
    private(set) var expandedVolumes = Set<String>()
    var supplementalRoots: Set<String> { Set(expandedRoots.map { $0.0.path }) }

    /// Extending a volume is a session-only choice. Reuse the exact same identity
    /// ledger so directory boundaries and shared file ownership remain disjoint.
    func expand(_ volume: StorageVolumeSnapshot, snapshot: StorageAnalysisSnapshot) {
        guard !running, canExtend, snapshot.id == batch, !expandedVolumes.contains(volume.id),
              snapshot.volumes.contains(volume), let session else { return }
        let baseline = reports, existing = indices, priorFailures = failures
        interrupted = false
        let token = generation + 1
        generation = token
        running = true
        meter = DirectoryScanMeter()
        for report in baseline { meter.record(report.root, entries: report.count, bytes: report.bytes) }
        currentRoot = volume.name
        finished = []
        worker = Task.detached(priority: .utility) { [weak self] in
            guard let owner = self else { return }
            do {
                guard let boundary = await session.directoryBoundary(revision: snapshot.accountingRevision) else {
                    await owner.finish(token, complete: false)
                    return
                }
                let base = volume.mountPath == "/" ? StorageReadScope.home : URL(fileURLWithPath: volume.mountPath)
                var info = stat()
                guard lstat(base.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                      VolumePathResolver.contains(path: base.path, in: volume.mountPath),
                      (try base.resourceValues(forKeys: [.volumeIsLocalKey])).volumeIsLocal == true else {
                    throw CocoaError(.fileReadNoPermission)
                }
                let device = info.st_dev
                guard existing[device] != nil || !baseline.contains(where: { $0.volumeID == volume.id }) else {
                    await owner.finish(token, complete: false)
                    return
                }
                var index = existing[device] ?? StorageDirectoryIndex(boundary: boundary)
                var missing = 0
                var additions: [(StorageFolder, StorageCoveragePurpose)] = []
                var results: [StorageDirectoryReport] = []
                let known = Set(baseline.map(\.root))
                let additional = StorageCoveragePlan.discover(base: base, volumeRoot: volume.mountPath != "/")
                    .filter { !known.contains($0.url.path) }
                var roots: [StorageCoveragePlan.Root] = additional
                let visible = try Self.remainingRoots(base: base, measured: known.union(additional.map { $0.url.path }))
                roots += visible.map { ($0, .localData) }
                for (root, purpose) in roots {
                    try Task.checkCancellation()
                    guard let folder = StorageFolder(root), folder.path == root.standardizedFileURL.path,
                          let safeRoot = folder.validatedURL else { missing += 1; continue }
                    await owner.advance(token, root.path, 0)
                    if let report = try index.scan(root: safeRoot, volumeID: volume.id, purpose: purpose, progress: { n, bytes in
                        Task { await owner.advance(token, root.path, n, bytes) }
                    }) {
                        await owner.advance(token, root.path, report.count, report.bytes)
                        additions.append((folder, purpose))
                        results.append(report)
                    }
                }
                try Task.checkCancellation()
                await owner.extended(token, volume.id, device, index, additions, results, priorFailures + missing)
            } catch { await owner.finish(token, complete: false) }
        }
    }

    nonisolated static func remainingRoots(base: URL, measured: Set<String>) throws -> [URL] {
        var parent = stat()
        guard lstat(base.path, &parent) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let skip = Set(["System", "Library", "Users", "Volumes", "Network", "private", "dev", "Mobile Documents",
                        "CloudStorage", "Backups.backupdb", "lost+found"])
        let urls = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isUbiquitousItemKey],
                                                              options: .skipsHiddenFiles)
        let known = Set(measured.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        return urls.filter { url in
            let name = url.lastPathComponent
            guard !name.hasPrefix("."), !skip.contains(name), !known.contains(url.standardizedFileURL.path),
                  !name.hasSuffix(".backupbundle"), !name.hasSuffix(".sparsebundle"),
                  !name.hasPrefix("iCloud"), !name.hasPrefix("OneDrive"), !name.hasPrefix("Dropbox") else { return false }
            var info = stat()
            guard lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_dev == parent.st_dev,
                  let location = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]) else { return false }
            return location.isUbiquitousItem != true
        }.sorted { $0.path < $1.path }
    }

    private func extended(_ token: Int, _ volume: String, _ device: dev_t, _ index: StorageDirectoryIndex,
                          _ folders: [(StorageFolder, StorageCoveragePurpose)], _ values: [StorageDirectoryReport], _ oldFailures: Int) {
        guard generation == token, running else { return }
        indices[device] = index
        expandedRoots.append(contentsOf: folders)
        expandedVolumes.insert(volume)
        reports.append(contentsOf: values)
        previous = reports
        failures = oldFailures + values.reduce(0) { $0 + $1.skipped }
        revision &+= 1
        finish(token, complete: true)
    }

    private func retain(_ index: StorageDirectoryIndex, device: dev_t, token: Int) {
        if generation == token && running { indices[device] = index }
    }

    func configure(session: StorageAnalysisSession, cache: URL?) {
        self.session = session
        self.cache = cache?.appendingPathExtension("directories")
    }

    nonisolated private static func read(_ file: URL) -> StorageDirectoryCache? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let saved = try? PropertyListDecoder().decode(StorageDirectoryCache.self, from: data),
              saved.version == 8, saved.home == StorageReadScope.home.path,
              saved.roots == StorageFolder.saved else { return nil }
        return saved
    }

    func prepare() async {
        guard session != nil else { return }
        let token = generation
        Task { [weak self] in
            let volumes = await Task.detached(priority: .userInitiated) { StorageAnalyzer.currentVolumeSnapshots() }.value
            if self?.generation == token { self?.initialVolumes = volumes }
        }
        guard let cache else { return }
        let saved = await Task.detached(priority: .userInitiated) {
            Self.read(cache.appendingPathExtension("summary")) ?? Self.read(cache)
        }.value
        guard let saved, token == generation, !Task.isCancelled else { return }
        previous = saved.reports
        completedRoots = saved.roots
        batch = saved.batch
        reports = saved.reports
        revision &+= 1
    }

    func invalidate() {
        cancel()
        forceNext = true
        workspace.lastProjection = SpaceProjection()
        workspace.lastInput = nil
        canExtend = false
        indices = [:]
        expandedRoots = []
        expandedVolumes = []
        pending = []
        reports = []
        previous = []
        batch = nil
        revision &+= 1
    }

    func cancel() {
        generation &+= 1
        worker?.cancel()
        worker = nil
        if running { interrupted = true }
        finished = []
        currentRoot = nil
        running = false
    }

    func start(snapshot: StorageAnalysisSnapshot, folders: [StorageFolder]) {
        guard let session else { return }
        cancel()
        canExtend = false
        indices = [:]
        let extraRoots = expandedRoots
        let token = generation, file = extraRoots.isEmpty ? cache : nil
        let mayReuse = !forceNext && completedRoots == folders
        let priorBatch = batch
        let previousResults = mayReuse ? previous : []
        forceNext = false
        interrupted = false
        running = true
        meter = DirectoryScanMeter()
        failures = 0
        worker = Task.detached(priority: .userInitiated) { [weak self] in
            guard let owner = self else { return }
            guard let boundary = await session.directoryBoundary(revision: snapshot.accountingRevision) else {
                await owner.finish(token, complete: false)
                return
            }
            let prior: [StorageDirectoryReport]
            if mayReuse, let file, let saved = Self.read(file), saved.batch == priorBatch {
                prior = saved.reports
            } else { prior = previousResults }
            guard !Task.isCancelled else { return }
            let home = StorageReadScope.home
            var roots = folders.compactMap(\.validatedURL)
            var unavailable = folders.count - roots.count
            let system = ["Downloads", "Library/Developer", "Library/Caches", "Library/Application Support",
                          "Library/Containers", "Library/Group Containers", "Library/Logs", ".Trash",
                          "Applications", "Developer", "Projects", "Library/Android", ".local/share/JetBrains",
                          ".cache", ".rustup", ".gradle", ".local/share"]
            roots.append(contentsOf: system.map { home.appending(path: $0) })
            roots.append(URL(fileURLWithPath: "/Applications", isDirectory: true))
            roots.append(URL(fileURLWithPath: "/Library/Developer", isDirectory: true))
            let additions = StorageCoveragePlan.automatic(home: home, volumes: snapshot.volumes, selected: roots)
            // A selected parent must not swallow a verified child (e.g. a VM bundle or a build cache).
            var candidates: [(URL, StorageCoveragePurpose?)] = additions.map { ($0.url, $0.purpose) }
            candidates += roots.map { ($0, nil) }
            candidates += extraRoots.compactMap { folder, purpose in folder.validatedURL.map { ($0, purpose) } }
            // Serial accounting for all roots on one device, bounded concurrency across devices.
            var groups: [dev_t: [(URL, String, StorageCoveragePurpose?)]] = [:]
            var seen = Set<String>()
            for (root, purpose) in candidates {
                guard !Task.isCancelled else { return }
                let canonical = root.resolvingSymlinksInPath().standardizedFileURL
                if purpose != nil && canonical.path != root.standardizedFileURL.path { continue }
                guard seen.insert(canonical.path).inserted else { continue }
                var info = stat()
                guard !canonical.pathComponents.contains("CloudStorage"), !canonical.pathComponents.contains("Mobile Documents") else {
                    unavailable += 1
                    continue
                }
                guard lstat(canonical.path, &info) == 0 else {
                    if errno != ENOENT { unavailable += 1 }
                    continue
                }
                guard let values = try? canonical.resourceValues(forKeys: [.volumeIsLocalKey, .isDirectoryKey, .isUbiquitousItemKey]),
                      values.isDirectory == true, values.volumeIsLocal == true, values.isUbiquitousItem != true,
                      let volume = snapshot.volumes.filter({ VolumePathResolver.contains(path: canonical.path, in: $0.mountPath) }).max(by: { $0.mountPath.count < $1.mountPath.count }) else {
                    unavailable += 1
                    continue
                }
                groups[info.st_dev, default: []].append((canonical, volume.id, purpose))
            }
            guard await owner.begin(token, batch: snapshot.id, missing: unavailable) else { return }
            do {
                try await withThrowingTaskGroup(of: Void.self) { tasks in
                    for (offset, pair) in groups.enumerated() {
                        let (device, group) = pair
                        if offset >= 2 { try await tasks.next() }
                        tasks.addTask {
                            var index = StorageDirectoryIndex(boundary: boundary)
                            for (root, volumeID, purpose) in group {
                                try Task.checkCancellation()
                                await owner.advance(token, root.path, 0)
                                let old = prior.first { $0.root == root.path }
                                let result = try index.scan(root: root, volumeID: volumeID, previous: old, purpose: purpose, progress: { n, bytes in
                                    Task { await owner.advance(token, root.path, n, bytes) }
                                }, partial: { value in
                                    Task { await owner.publish(token, root.path, value, complete: false) }
                                })
                                await owner.publish(token, root.path, result, complete: true)
                            }
                            await owner.retain(index, device: device, token: token)
                        }
                    }
                    try await tasks.waitForAll()
                }
            } catch { await owner.finish(token, complete: false); return }
            guard !Task.isCancelled, let results = await owner.commit(token, folders) else { return }
            if let file {
                var value = StorageDirectoryCache(version: 8, home: home.path, batch: snapshot.id, roots: folders,
                                                   reports: results.map(\.displaySummary))
                if let data = try? PropertyListEncoder().encode(value), !Task.isCancelled {
                    try? data.write(to: file.appendingPathExtension("summary"), options: .atomic)
                }
                value = StorageDirectoryCache(version: 8, home: home.path, batch: snapshot.id, roots: folders, reports: results)
                if let data = try? PropertyListEncoder().encode(value), !Task.isCancelled {
                    try? data.write(to: file, options: .atomic)
                }
            }
        }
    }

    private func begin(_ token: Int, batch: UUID, missing: Int) -> Bool {
        guard token == generation, running else { return false }
        pending = previous
        self.batch = batch
        reports = []
        failures = missing
        measuring.removeAll()
        revision &+= 1
        return true
    }

    private func advance(_ token: Int, _ root: String, _ count: Int, _ bytes: UInt64 = 0) {
        guard token == generation, running, !finished.contains(root) else { return }
        meter.record(root, entries: count, bytes: bytes)
        currentRoot = (root as NSString).lastPathComponent
    }

    private func publish(_ token: Int, _ root: String, _ value: StorageDirectoryReport?, complete: Bool) {
        guard token == generation, running, !finished.contains(root) else { return }
        if let value { meter.record(root, entries: value.count, bytes: value.bytes) }
        if complete {
            finished.insert(root)
            measuring.remove(root)
            pending.removeAll { $0.root == root }
            failures += value?.skipped ?? 0
        } else {
            // A refresh keeps the previous complete rows interactive until this root is reconciled.
            guard !pending.contains(where: { $0.root == root }) else { return }
            measuring.insert(root)
        }
        if let value {
            if let pos = reports.firstIndex(where: { $0.root == root }) {
                guard complete || reports[pos].count < value.count else { return }
                reports[pos] = value
            } else { reports.append(value) }
        }
        revision &+= 1
    }

    private func commit(_ token: Int, _ folders: [StorageFolder]) -> [StorageDirectoryReport]? {
        guard token == generation else { return nil }
        pending = []
        revision &+= 1
        previous = reports
        canExtend = true
        completedRoots = folders
        finish(token, complete: true)
        return reports
    }

    private func finish(_ token: Int, complete: Bool) {
        guard token == generation else { return }
        running = false
        interrupted = !complete
        currentRoot = nil
    }
}
