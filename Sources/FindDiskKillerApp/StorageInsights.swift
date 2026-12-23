import Darwin
import Foundation
import FindDiskKillerCore

struct StorageFolder: Codable, Identifiable, Hashable, Sendable {
    let path: String
    let volume: String
    let inode: UInt64
    var id: String { path }

    init?(_ location: URL) {
        let url = location.resolvingSymlinksInPath().standardizedFileURL
        var info = stat()
        guard url.path != "/", url.path != StorageReadScope.home.resolvingSymlinksInPath().path, url.path != FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path,
              lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsLocalKey]),
              let uuid = values.volumeUUIDString, values.volumeIsLocal == true else { return nil }
        path = url.path
        volume = uuid
        inode = info.st_ino
    }

    var validatedURL: URL? {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return StorageFolder(url) == self ? url : nil
    }

    static let key = "storage.readOnlyRoots.v1"
    static var saved: [Self] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key) else {
                if StorageReadScope.isReadOnly, let root = ProcessInfo.processInfo.environment["FDK_REVIEW_STORAGE_FOLDER"],
                   let folder = StorageFolder(URL(fileURLWithPath: root, isDirectory: true)) { return [folder] }
                return []
            }
            return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }
}

struct StorageTrend: Codable, Sendable, Equatable {
    let date: Date
    let scope: [String]
    let bytes: UInt64
    func change(from earlier: Self?) -> Int64? {
        guard let earlier, earlier.scope == scope, date > earlier.date else { return nil }
        return Int64(clamping: bytes) - Int64(clamping: earlier.bytes)
    }
}

enum StoragePeriod: Int, CaseIterable, Identifiable {
    case last = 0, day = 1, week = 7, month = 30
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .last: L10n.text("上次分析")
        case .day: L10n.text("24 小时")
        case .week: L10n.text("7 天")
        case .month: L10n.text("30 天")
        }
    }
}

struct StorageTrends: Codable, Sendable {
    private(set) var history: [String: [StorageTrend]] = [:]
    private(set) var batch: UUID?

    mutating func record(_ snapshot: StorageAnalysisSnapshot, updated: Set<StorageSourceID>) {
        guard batch != snapshot.id else { return }
        batch = snapshot.id
        for result in snapshot.results where updated.contains(result.id) && result.isComplete {
            let paths = Set(result.components.compactMap(\.rootPath))
            guard !paths.isEmpty else { continue }
            let volumes = snapshot.volumes.filter { volume in volume.sourceUsages.contains { $0.sourceID == result.id } }
            let scope = (Array(paths) + volumes.map(\.id)).sorted()
            let point = StorageTrend(date: snapshot.scannedAt, scope: scope, bytes: result.allocatedBytes)
            let key = result.id.rawValue
            var points = history[key] ?? []
            guard points.last.map({ $0.date < point.date }) ?? true else { continue }
            if points.last?.scope != point.scope { points = [] }
            let cutoff = point.date.addingTimeInterval(-32 * 86400)
            points.removeAll { $0.date < cutoff }
            // Preserve the immediate predecessor as well as hourly baselines.
            if points.count >= 3 && point.date.timeIntervalSince(points[points.count - 3].date) < 3600 {
                points.remove(at: points.count - 2)
            }
            points.append(point)
            history[key] = Array(points.suffix(2400))
        }
    }

    func delta(_ id: StorageSourceID, period: StoragePeriod) -> Int64? {
        guard let points = history[id.rawValue], let newest = points.last else { return nil }
        let cutoff = newest.date.addingTimeInterval(-Double(period.rawValue) * 86400)
        if period == .last { return newest.change(from: points.dropLast().last) }
        var low = 0
        var high = points.count - 1
        while low < high {
            let middle = (low + high) / 2
            if points[middle].date <= cutoff { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let baseline = points[low - 1]
        guard cutoff.timeIntervalSince(baseline.date) <= 86400 else { return nil }
        return newest.change(from: baseline)
    }
}

actor StorageTrendStore {
    private var revision: UInt64 = 0
    func load(_ url: URL?) -> StorageTrends {
        guard let url, let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(StorageTrends.self, from: data) else { return .init() }
        return value
    }
    func save(_ value: StorageTrends, at url: URL?, revision: UInt64) {
        guard let url, revision > self.revision else { return }
        self.revision = revision
        try? JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}

struct StorageDirectoryRow: Identifiable, Sendable {
    let url: URL
    let directory: Bool
    var id: String { url.path }
    var bytes: UInt64 = 0
}

struct StorageDirectoryScan: Sendable {
    var rows: [StorageDirectoryRow] = []
    var skipped = 0
    var entries = 0
    var allocated: UInt64 = 0

    // Hard-linked files are assigned to the first lexical child containing them.
    static func measure(_ root: URL, progress: @Sendable (Int) -> Void) throws -> Self {
        let manager = FileManager.default
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let children = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
        var result = Self()
        var hardLinks = Set<UInt64>()
        var last = ContinuousClock.now
        var failures = 0
        for child in children {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(child.path, &info) == 0, rootInfo.st_dev == info.st_dev else { result.skipped += 1; continue }
            var row = StorageDirectoryRow(url: child, directory: info.st_mode & S_IFMT == S_IFDIR)
            func count(_ value: stat) {
                if value.st_mode & S_IFMT != S_IFDIR && value.st_nlink > 1 && !hardLinks.insert(value.st_ino).inserted { return }
                row.bytes += UInt64(max(0, value.st_blocks)) * 512
                result.entries += 1
                if result.entries.isMultiple(of: 512), last.duration(to: .now) > .milliseconds(200) {
                    last = .now
                    progress(result.entries)
                }
            }
            count(info)
            if row.directory {
                if let walker = manager.enumerator(at: child, includingPropertiesForKeys: nil,
                    errorHandler: { _, _ in failures += 1; return true }) {
                    for case let file as URL in walker {
                        try Task.checkCancellation()
                        guard lstat(file.path, &info) == 0, info.st_dev == rootInfo.st_dev else {
                            walker.skipDescendants()
                            result.skipped += 1
                            continue
                        }
                        if info.st_mode & S_IFMT == S_IFLNK { walker.skipDescendants() }
                        count(info)
                    }
                } else { failures += 1 }
            }
            result.allocated += row.bytes
            result.rows.append(row)
        }
        result.skipped += failures
        result.rows.sort { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        return result
    }
}
