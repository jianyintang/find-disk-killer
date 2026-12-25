import CFindDiskKiller
import Darwin
import Foundation

/// A single consumer keeps accounting deterministic. Workers only open verified
/// directories and read the first batch. At most four 64 KiB buffers are in flight.
final class StorageReadAhead: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "storage.metadata", qos: .userInitiated, attributes: .concurrent)
    private let done = DispatchGroup()
    private var reader: OpaquePointer?

    init(path: String, device: UInt64, inode: UInt64, measurePrivate: Bool = false) {
        done.enter()
        Self.queue.async { [self] in
            reader = measurePrivate ? dm_storage_prefetch_private(path, device, inode) : dm_storage_prefetch(path, device, inode)
            done.leave()
        }
    }

    // Called exactly once, by the consumer, after the worker publishes its handle.
    func take() -> OpaquePointer? {
        done.wait()
        defer { reader = nil }
        return reader
    }

    deinit { if let reader { dm_storage_close(reader) } }
}

public struct StorageDirectoryBoundary: Sendable {
    let paths: [String]
    let contains: @Sendable (UInt64, UInt64) -> Bool
    init(paths: [String], contains: @escaping @Sendable (UInt64, UInt64) -> Bool) {
        self.paths = paths
        self.contains = contains
    }
}

public enum StorageDirectoryKind: String, Codable, Hashable, Sendable {
    case folder, target, dependencies, swiftBuild, derived, build, git, environment, package, large, media, diskImage

    static let directories: [String: Self] = [
        "target": .target, "node_modules": .dependencies, ".build": .swiftBuild,
        "DerivedData": .derived, ".next": .build, ".turbo": .build, "build": .build,
        "CMakeFiles": .build, ".gradle": .build, "dist": .build, "Pods": .dependencies,
        ".git": .git, ".venv": .environment, "venv": .environment, ".nuxt": .build
    ]

    static func file(_ path: String) -> Self {
        switch (path as NSString).pathExtension.lowercased() {
        case "pkg", "dmg", "xip", "ipsw", "zip", "7z", "tar", "gz", "rar": .package
        case "mov", "mp4", "mkv", "avi", "webm", "wav": .media
        case "raw", "iso", "img", "qcow2", "vmdk", "sparseimage": .diskImage
        default: .large
        }
    }
}

/// The producer is identified by local project metadata, never by the display name alone.
public enum StorageProjectTool: String, Codable, Sendable, CaseIterable {
    case cargo, maven, node, pods, swift, xcode, gradle, cmake, next, nuxt, turbo, javascript, git, python
}

/// Coarse purposes for additional read-only measurements. They are never cleanup sources.
public enum StorageCoveragePurpose: String, Codable, Sendable {
    case testRuns, packageStore, tooling, systemResources, appSupport, localData
    case goBuild, goModules, cargoRegistry, npmStore, uvStore, cargoOutput, playwrightBrowsers
    case systemJournal, virtualMachine

    public var cacheMarkers: [String]? {
        switch self {
        case .goBuild: ["README", "00/", "ff/"]
        case .goModules: ["cache/download/", "cache/download/sumdb/"]
        case .cargoRegistry: ["registry/index/", "registry/cache/"]
        case .npmStore: ["_cacache/content-v2/", "_cacache/index-v5/"]
        case .uvStore: ["CACHEDIR.TAG", "archive-v0/"]
        case .cargoOutput: [".rustc_info.json", "CACHEDIR.TAG"]
        case .playwrightBrowsers: [".links/", "INSTALLATION_COMPLETE"]
        default: nil
        }
    }
}

/// These aggregates are advisory. A directory name can never produce a cleanup target.
public struct StorageDirectoryItem: Identifiable, Codable, Equatable, Sendable {
    public let path: String
    public let kind: StorageDirectoryKind
    public let volumeID: String
    public let root: String
    public let isFile: Bool
    public var id: String { (coveragePurpose == .testRuns ? "runs" : kind.rawValue) + "|" + path }
    public internal(set) var bytes: UInt64 = 0
    public internal(set) var logicalBytes: UInt64 = 0
    public internal(set) var count = 0
    public internal(set) var modified: TimeInterval = 0
    public internal(set) var sharedBytes: UInt64 = 0
    public internal(set) var coveragePurpose: StorageCoveragePurpose?
    public internal(set) var tool: StorageProjectTool?
    public internal(set) var markers: [String]?
    public internal(set) var manifest = false
    public internal(set) var lockfile = false
    public internal(set) var previousBytes: UInt64?

    mutating func record(_ entry: stat, allocated: UInt64, shared: Bool) {
        bytes &+= allocated
        logicalBytes &+= UInt64(max(0, entry.st_size))
        count += 1
        modified = max(modified, TimeInterval(entry.st_mtimespec.tv_sec))
        if shared { sharedBytes &+= allocated }
    }
}

public struct StorageDirectoryReport: Codable, Sendable {
    public let root: String
    public let volumeID: String
    public let date: Date
    public let items: [StorageDirectoryItem]
    public let skipped: Int
    public let count: Int
    public let bytes: UInt64
    public let sharedBytes: UInt64
    public let linksExcluded: Int
    public var reused: Bool = false
    fileprivate let inode: UInt64
    fileprivate let device: UInt64
    fileprivate let cursor: UInt64
    fileprivate let excluded: [String]
    fileprivate let stamp: UInt64
    fileprivate let directories: [String]
    fileprivate let observedCount: UInt64
    public internal(set) var excludedSharedBytes: UInt64? = nil
    public internal(set) var fallbackAllocationBytes: UInt64? = nil

    /// A small launch-time record. No validation cursor means it can never authorize reuse.
    public var displaySummary: Self {
        Self(root: root, volumeID: volumeID, date: date, items: items, skipped: skipped, count: count,
             bytes: bytes, sharedBytes: sharedBytes, linksExcluded: linksExcluded, reused: reused,
             inode: inode, device: device, cursor: 0, excluded: [], stamp: 0, directories: [], observedCount: 0, excludedSharedBytes: excludedSharedBytes, fallbackAllocationBytes: fallbackAllocationBytes)
    }
}

public enum StorageRunEvidence {
    public static func isDay(_ name: String) -> Bool {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0].count == 4 && parts[1].count == 2 && parts[2].count == 2
            && (1970...9999).contains(Int(parts[0]) ?? 0) && (1...12).contains(Int(parts[1]) ?? 0)
            && (1...31).contains(Int(parts[2]) ?? 0)
    }

    // A run receipt identifies a completed invocation, not the command it ran.
    // Xcode also writes result bundles for builds and archives without tests.
    static func xcodeResult(_ path: String, device: dev_t) -> Bool {
        let root = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return false }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_dev == device, info.st_uid == getuid(),
              fstatat(root, "Data", &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device else { return false }
        let fd = openat(root, "Info.plist", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 65536 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? file.read(upToCount: Int(info.st_size)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = plist["rootId"] as? String, !id.isEmpty,
              let version = plist["version"] as? [String: Any], version["major"] is Int else { return false }
        return true
    }

    // Only read a bounded regular file, never a link, pipe, device or mounted child.
    public static func hasReceipt(_ path: String, device: dev_t) -> Bool {
        let root = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return false }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_dev == device, info.st_uid == getuid(),
              fstatat(root, "reports", &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device, info.st_uid == getuid() else { return false }
        let fd = openat(root, "run-finished.txt", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_dev == device,
              info.st_uid == getuid(), info.st_size > 0, info.st_size <= 4096 else { return false }
        var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
        guard read(fd, &buffer, buffer.count) == info.st_size else { return false }
        let lines = String(decoding: buffer, as: UTF8.self).split(whereSeparator: \.isNewline)
        return lines.contains { $0.hasPrefix("finished=") && $0.count > 9 }
            && lines.contains { $0.hasPrefix("exit=") && Int32($0.dropFirst(5)) != nil }
    }
}

public struct StorageDirectoryIndex: Sendable {
    private let boundary: StorageDirectoryBoundary
    private let excluded: Set<String>
    private var links: Set<StoragePathIdentity> = []
    private var rootKeys = Set<StoragePathIdentity>()
    private var linkedRoots: [String] = []

    public init(boundary: StorageDirectoryBoundary) {
        self.boundary = boundary
        excluded = Set(boundary.paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path })
    }

    private struct Directory {
        let path: String
        let ino: UInt64
        let bucket: Int?
        let project: Bool
    }

    /// Roots are visited in priority order. A parent requested later skips already measured subtrees.
    public mutating func scan(root: URL, volumeID: String, previous: StorageDirectoryReport? = nil,
                              purpose: StorageCoveragePurpose? = nil,
                              progress: @Sendable (Int, UInt64) -> Void = { _, _ in },
                              partial: (@Sendable (StorageDirectoryReport) -> Void)? = nil) throws -> StorageDirectoryReport? {
        let path = root.resolvingSymlinksInPath().standardizedFileURL.path
        if purpose != nil && root.standardizedFileURL.path != path { return nil }
        var info = stat()
        guard path != "/", lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              !excluded.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
              !linkedRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { return nil }
        let dev = UInt64(info.st_dev), ino = info.st_ino
        guard !boundary.contains(dev, ino), rootKeys.insert(.init(device: dev, inode: ino)).inserted else { return nil }
        let children = Set(excluded.union(linkedRoots).filter { $0.hasPrefix(path + "/") })
        linkedRoots.append(path)
        let start = dm_storage_event_cursor()
        // Shared extents may change when a different clone is modified outside this tree.
        if purpose == nil, let old = previous, old.excludedSharedBytes == nil, old.root == path, old.device == dev, old.inode == ino,
           old.volumeID == volumeID, old.excluded == children.sorted(), old.skipped == 0,
           old.sharedBytes == 0, old.linksExcluded == 0, !old.directories.isEmpty,
           old.cursor > 0, dm_storage_history_clean(path, old.cursor) != 0,
           try Self.validate(old, root: info) {
            var reused = old
            reused.reused = true
            return reused
        }
        var directories: [String] = []
        var stamp = Self.digest(info), observed: UInt64 = 1
        var skipped = 0, count = 0, bytes: UInt64 = 0, sharedBytes: UInt64 = 0, duplicates = 0
        var withheld: UInt64 = 0, fallback: UInt64 = 0
        var rows: [StorageDirectoryItem] = [.init(path: path, kind: .folder, volumeID: volumeID, root: path, isFile: false, coveragePurpose: purpose)]
        if let markers = purpose?.cacheMarkers { rows[0].markers = markers }
        // Bundled dependencies belong to the app. Never suggest rebuilding them as a user project.
        let protectedRoot = (purpose != nil && purpose != .localData) || ["Applications", "Application Support", "Containers", "Group Containers", "Caches", "Logs", ".Trash", ".cache", "VirtualMachines", "Virtual Machines.localized"].contains(root.lastPathComponent)
        var stack = [Directory(path: path, ino: ino, bucket: nil, project: protectedRoot)]
        var runBuckets: [String: Int] = [:]
        var lastUpdate = ContinuousClock.now
        var ahead: [(Directory, StorageReadAhead)] = []
        while !stack.isEmpty || !ahead.isEmpty {
            try Task.checkCancellation()
            while ahead.count < 4, let dir = stack.popLast() {
                ahead.append((dir, StorageReadAhead(path: dir.path, device: dev, inode: dir.ino, measurePrivate: purpose != nil)))
            }
            let (dir, read) = ahead.removeFirst()
            guard let reader = read.take() else { skipped += 1; continue }
            defer { dm_storage_close(reader) }
            if purpose == nil, directories.count <= 65_536 { directories.append(dir.path) }
            let day = dir.path.suffix(10)
            let runRoot: String? = !dir.project && dir.path.hasSuffix("/runs/" + day)
                && StorageRunEvidence.isDay(String(day)) ? String(dir.path.dropLast(11)) : nil
            var name: UnsafePointer<CChar>?
            while true {
                let code = dm_storage_next(reader, &info, &name)
                if code == 0 { break }
                if code == -1 { skipped += 1; break }
                guard code > 0, let name else { skipped += 1; continue }
                observed += 1
                stamp &+= Self.digest(info)
                if observed.isMultiple(of: 1024) { try Task.checkCancellation() }
                // Emit scalar counters independently of the much larger row snapshots.
                if observed.isMultiple(of: 8_192), lastUpdate.duration(to: .now) >= .milliseconds(180) {
                    lastUpdate = .now
                    progress(count, bytes)
                }
                if observed.isMultiple(of: 131_072), let partial {
                    partial(StorageDirectoryReport(root: path, volumeID: volumeID, date: Date(), items: rows,
                        skipped: skipped, count: count, bytes: bytes, sharedBytes: sharedBytes, linksExcluded: duplicates,
                        inode: ino, device: dev, cursor: 0, excluded: [], stamp: 0, directories: [], observedCount: observed,
                        excludedSharedBytes: purpose == nil ? nil : withheld, fallbackAllocationBytes: purpose == nil ? nil : fallback))
                }
                guard info.st_dev == dev_t(dev) else { continue }
                let type = info.st_mode & S_IFMT
                guard type == S_IFREG || type == S_IFDIR else { continue }
                var size = UInt64(max(0, info.st_blocks)) * 512
                let shared = type == S_IFREG && info.st_nlink > 1
                var index = dir.bucket ?? 0
                // Keep a package or journal together and avoid materializing every child path.
                if type == S_IFDIR || (!dir.project && size >= 128 * 1_024 * 1_024) || !children.isEmpty {
                    guard let component = String(validatingCString: name) else { skipped += 1; continue }
                    let child = dir.path + "/" + component
                    guard !children.contains(child) else { continue }
                    if type == S_IFDIR && (component == "CloudStorage" || component == "Mobile Documents") {
                        skipped += 1
                        continue
                    }
                    if type == S_IFDIR {
                        let resultBundle = !dir.project && component.hasSuffix(".xcresult")
                            && StorageRunEvidence.xcodeResult(child, device: info.st_dev)
                        if let runRoot = resultBundle ? child : runRoot,
                           resultBundle || StorageRunEvidence.hasReceipt(child, device: info.st_dev) {
                            if let existing = runBuckets[runRoot] { index = existing }
                            else {
                                index = rows.count
                                runBuckets[runRoot] = index
                                // Keep the actual path for Finder. The bucket contains verified batches only.
                                var row = StorageDirectoryItem(path: runRoot, kind: .folder, volumeID: volumeID,
                                                              root: path, isFile: false, coveragePurpose: .testRuns)
                                row.markers = resultBundle ? ["Xcode", "Info.plist", "rootId", "Data/"]
                                    : ["runs/YYYY-MM-DD/*/run-finished.txt", "finished", "exit", "reports/"]
                                rows.append(row)
                            }
                            stack.append(Directory(path: child, ino: info.st_ino, bucket: index, project: true))
                            rows[index].record(info, allocated: size, shared: false)
                            count += 1
                            bytes &+= size
                            continue
                        }
                        let bundled = component.hasSuffix(".app") || component.hasSuffix(".photoslibrary") || component.hasSuffix(".framework")
                        let candidate = dir.project || bundled ? nil : StorageDirectoryKind.directories[component]
                        let evidence = candidate.flatMap { _ in
                            Self.evidence(component, parent: dir.path, child: child, device: info.st_dev, inode: info.st_ino)
                        }
                        let kind = evidence == nil ? nil : candidate
                        if kind != nil || (dir.bucket == nil && purpose?.cacheMarkers == nil && purpose != .virtualMachine && purpose != .systemJournal) {
                            index = rows.count
                            var row = StorageDirectoryItem(path: child, kind: kind ?? .folder, volumeID: volumeID, root: path, isFile: false, coveragePurpose: purpose)
                            if let evidence {
                                row.tool = evidence.tool
                                row.markers = evidence.markers
                                row.manifest = evidence.manifest
                                row.lockfile = evidence.locked
                            }
                            rows.append(row)
                        }
                        stack.append(Directory(path: child, ino: info.st_ino, bucket: index, project: dir.project || bundled || kind != nil))
                    } else if size >= 128 * 1_024 * 1_024 && !dir.project {
                        index = rows.count
                        rows.append(.init(path: child, kind: .file(component), volumeID: volumeID, root: path, isFile: true, coveragePurpose: purpose))
                    }
                }
                if shared {
                    let key = StoragePathIdentity(device: dev, inode: info.st_ino)
                    guard links.insert(key).inserted, !boundary.contains(dev, info.st_ino) else { duplicates += 1; continue }
                }
                if purpose != nil, type == S_IFREG {
                    let unique = dm_storage_private_bytes(reader)
                    if unique >= 0 {
                        withheld += size - UInt64(unique)
                        size = UInt64(unique)
                    } else { fallback += size }
                }
                if shared { sharedBytes &+= size }
                rows[index].record(info, allocated: size, shared: shared)
                count += 1
                bytes &+= size
            }
        }
        try Task.checkCancellation()
        if let previous, previous.volumeID == volumeID, previous.inode == ino,
           previous.items.first?.coveragePurpose == purpose,
           previous.skipped == 0, skipped == 0, previous.excluded == children.sorted() {
            let old = Dictionary(previous.items.map { ($0.id, $0.bytes) }, uniquingKeysWith: max)
            for i in rows.indices { rows[i].previousBytes = old[rows[i].id] }
        }
        return StorageDirectoryReport(root: path, volumeID: volumeID, date: Date(), items: rows.filter { $0.bytes > 0 },
            skipped: skipped, count: count, bytes: bytes, sharedBytes: sharedBytes, linksExcluded: duplicates,
            inode: ino, device: dev, cursor: start, excluded: children.sorted(), stamp: stamp,
            directories: directories.count > 65_536 ? [] : directories, observedCount: observed,
            excludedSharedBytes: purpose == nil ? nil : withheld, fallbackAllocationBytes: purpose == nil ? nil : fallback)
    }

    private static func digest(_ entry: stat) -> UInt64 {
        dm_storage_stamp(entry.st_ino, Int64(entry.st_ctimespec.tv_sec), Int64(entry.st_ctimespec.tv_nsec))
    }

    private static func validate(_ previous: StorageDirectoryReport, root: stat) throws -> Bool {
        var stamp = digest(root), n: UInt64 = 1
        for dir in previous.directories {
            try Task.checkCancellation()
            guard dm_storage_directory_stamp(dir, &stamp, &n) == 1 else { return false }
        }
        return stamp == previous.stamp && n == previous.observedCount
    }

    struct Evidence {
        let tool: StorageProjectTool
        var markers: [String]
        var manifest = false
        var locked = false
    }

    // Probe only candidate directories. Never inherit a manifest from an arbitrary
    // ancestor, follow a marker symlink, open a file, or infer that anything is disposable.
    static func evidence(_ name: String, parent: String, child: String,
                         device: dev_t, inode: ino_t) -> Evidence? {
        var dir = stat()
        guard lstat(child, &dir) == 0, dir.st_mode & S_IFMT == S_IFDIR,
              dir.st_ino == inode, dir.st_dev == device else { return nil }
        func exists(_ base: String, _ marker: String, folder: Bool = false) -> Bool {
            var value = stat()
            return lstat(base + "/" + marker, &value) == 0 && value.st_dev == device
                && value.st_mode & S_IFMT == (folder ? S_IFDIR : S_IFREG)
        }
        func file(_ marker: String) -> Bool { exists(child, marker) }
        func subfolder(_ marker: String) -> Bool { exists(child, marker, folder: true) }
        func project(_ tool: StorageProjectTool, _ files: [String], locks: [String] = []) -> Evidence? {
            guard let marker = files.first(where: { exists(parent, $0) }) else { return nil }
            let lock = locks.first { exists(parent, $0) }
            return Evidence(tool: tool, markers: [marker, lock].compactMap { $0 }, manifest: true, locked: lock != nil)
        }
        switch name {
        case "target":
            if var cargo = project(.cargo, ["Cargo.toml"], locks: ["Cargo.lock"]) {
                if file(".rustc_info.json") { cargo.markers.append(".rustc_info.json"); return cargo }
                for profile in ["debug", "release"] where subfolder(profile) {
                    if exists(child + "/" + profile, ".fingerprint", folder: true) {
                        cargo.markers.append(profile + "/.fingerprint")
                        return cargo
                    }
                }
            }
            if var maven = project(.maven, ["pom.xml"]), subfolder("maven-status") {
                maven.markers.append("maven-status")
                return maven
            }
            return nil
        case "node_modules":
            if let node = project(.node, ["package.json"], locks: ["pnpm-lock.yaml", "yarn.lock", "package-lock.json", "bun.lock", "bun.lockb", "npm-shrinkwrap.json"]) { return node }
            if let marker = [".package-lock.json", ".modules.yaml", ".yarn-integrity"].first(where: file) {
                return Evidence(tool: .node, markers: [marker], locked: true)
            }
        case "Pods":
            if file("Manifest.lock") { return Evidence(tool: .pods, markers: ["Manifest.lock"], locked: true) }
            return project(.pods, ["Podfile"], locks: ["Podfile.lock"])
        case ".build": return project(.swift, ["Package.swift"], locks: ["Package.resolved"])
        case "DerivedData":
            if subfolder("ModuleCache.noindex") { return Evidence(tool: .xcode, markers: ["ModuleCache.noindex"]) }
            if subfolder("Build") && subfolder("Index.noindex") { return Evidence(tool: .xcode, markers: ["Build", "Index.noindex"]) }
        case ".git":
            if file("HEAD") && subfolder("objects") && subfolder("refs") { return Evidence(tool: .git, markers: ["HEAD", "objects", "refs"]) }
        case ".venv", "venv":
            if file("pyvenv.cfg") { return Evidence(tool: .python, markers: ["pyvenv.cfg"]) }
        case "CMakeFiles": return project(.cmake, ["CMakeCache.txt"])
        case "build", ".gradle":
            if name == "build", file("CMakeCache.txt") { return Evidence(tool: .cmake, markers: ["CMakeCache.txt"]) }
            return project(.gradle, ["build.gradle.kts", "build.gradle", "settings.gradle", "settings.gradle.kts"])
        case ".next": return project(.next, ["next.config.js", "next.config.ts", "next.config.mjs"])
        case ".nuxt": return project(.nuxt, ["nuxt.config.ts", "nuxt.config.js", "nuxt.config.mjs"])
        case ".turbo": return project(.turbo, ["turbo.json"])
        case "dist": return project(.javascript, ["vite.config.js", "vite.config.ts", "webpack.config.js", "rollup.config.js"])
        default: break
        }
        return nil
    }
}
