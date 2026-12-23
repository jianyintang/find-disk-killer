import Foundation

public struct DiskTraceMount: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var path: String
    public var device: String
    public var physicalDevices: [String]
    public var caseSensitive: Bool
    public var deviceAliases: [String]?
    public var containerDevice: String?

    public init(id: String, name: String, path: String, device: String,
                physicalDevices: [String], caseSensitive: Bool = true, deviceAliases: [String] = [], containerDevice: String? = nil) {
        self.id = id; self.name = name; self.path = path; self.device = device
        self.physicalDevices = physicalDevices; self.caseSensitive = caseSensitive
        self.deviceAliases = deviceAliases; self.containerDevice = containerDevice
    }
}

public struct DiskTraceTarget: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case volume, physicalDisk }
    public var id: String
    public var name: String
    public var kind: Kind
    public var mounts: [DiskTraceMount]
    public var allMounts: [DiskTraceMount]
    public var physicalDevices: [String]
    public var registryID: UInt64?

    public init(id: String, name: String, kind: Kind, mounts: [DiskTraceMount],
                allMounts: [DiskTraceMount], physicalDevices: [String], registryID: UInt64? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.mounts = mounts
        self.allMounts = allMounts; self.physicalDevices = physicalDevices; self.registryID = registryID
    }

    /// Lexical normalization: no filesystem lookups on the hot event path.
    public static func canonicalPath(_ value: String) -> String {
        var path = value
        let prefix = "/System/Volumes/Data"
        if path == prefix { path = "/" }
        else if path.hasPrefix(prefix + "/") { path = String(path.dropFirst(prefix.count)) }
        if path == "/var" || path.hasPrefix("/var/") || path == "/tmp" || path.hasPrefix("/tmp/") {
            path = "/private" + path
        }
        return lexicalPath(path)
    }

    private static func lexicalPath(_ path:String) -> String {
        var components: [Substring] = []
        for component in path.split(separator:"/") {
            if component == "." { continue }
            if component == ".." {
                if components.last != nil && components.last != ".." { components.removeLast() }
                else if !path.hasPrefix("/") { components.append(component) }
            } else { components.append(component) }
        }
        return (path.hasPrefix("/") ? "/" : "") + components.joined(separator:"/")
    }

    public func mount(for path: String) -> DiskTraceMount? {
        guard path.hasPrefix("/") else { return nil }
        let raw = Self.lexicalPath(path)
        let candidate = Self.canonicalPath(raw)
        return allMounts.filter { mount in
            let root = Self.canonicalPath(mount.path)
            let p = mount.caseSensitive ? candidate : candidate.lowercased()
            let r = mount.caseSensitive ? root : root.lowercased()
            return p == r || p.hasPrefix(r == "/" ? "/" : r + "/")
        }.max { lhs,rhs in
            let left = Self.canonicalPath(lhs.path).count, right = Self.canonicalPath(rhs.path).count
            if left != right { return left < right }
            // System and Data have the same canonical root. Preserve the
            // explicit mount prefix when present; otherwise prefer System /.
            func score(_ mount:DiskTraceMount) -> Int {
                raw == mount.path || raw.hasPrefix(mount.path == "/" ? "/" : mount.path+"/") ? mount.path.count : 0
            }
            return score(lhs) < score(rhs)
        }
    }

    public func contains(path: String) -> Bool {
        let candidate = Self.canonicalPath(path)
        guard candidate.hasPrefix("/"), candidate != "/dev", !candidate.hasPrefix("/dev/"),
              let match = mount(for:path) else { return false }
        return mounts.contains { $0.id == match.id }
    }

    public func contains(device: String) -> Bool {
        guard device != "/dev/NOTFOUND", device != "/dev/UNKNOWN" else { return false }
        let bsd = device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device
        return mounts.contains { $0.device == bsd || ($0.deviceAliases ?? []).contains(bsd)
            || (kind == .physicalDisk && $0.containerDevice == bsd) }
            || (kind == .physicalDisk && physicalDevices.contains(bsd))
    }
}

public struct DiskTraceProcess: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var pid: Int32?
    public var startAbstime: UInt64?
    public var applicationID: String?
    public var applicationName: String?
    public init(id: String, name: String, pid: Int32? = nil, startAbstime: UInt64? = nil,
                applicationID: String? = nil, applicationName: String? = nil) {
        self.id = id; self.name = name; self.pid = pid; self.startAbstime = startAbstime
        self.applicationID = applicationID; self.applicationName = applicationName
    }
}

public struct DiskTraceEvent: Codable, Identifiable, Sendable {
    public var id: Int64 = 0
    public var timestamp: Date
    public var operation: String
    public var layer: String
    public var direction: String
    public var bytes: UInt64?
    public var path: String?
    public var device: String?
    public var process: DiskTraceProcess
    public var attribution: String
    public var succeeded: Bool
    public init(timestamp: Date, operation: String, layer: String, direction: String,
                bytes: UInt64?, path: String?, device: String?, process: DiskTraceProcess,
                attribution: String, succeeded: Bool = true) {
        self.timestamp = timestamp; self.operation = operation; self.layer = layer
        self.direction = direction; self.bytes = bytes; self.path = path; self.device = device
        self.process = process; self.attribution = attribution; self.succeeded = succeeded
    }
}

public struct DiskTraceQuery: Equatable, Sendable {
    public enum Dimension: String, CaseIterable, Sendable { case directory, process, application, file }
    public enum Sort: String, CaseIterable, Sendable { case total, read, write, events }
    public var start: Date?
    public var end: Date?
    public var direction: String?
    public var processID: String?
    public var applicationID: String?
    public var directory: String?
    public var file: String?
    public var search = ""
    public var layer = "request"
    public var includeDiagnostics = false
    public var diagnosticReason: String?
    public var sort: Sort = .total
    public var page = 0
    public var pageSize = 100
    public init() {}
}

public struct DiskTraceTotals: Codable, Sendable {
    public var readBytes: UInt64 = 0
    public var writeBytes: UInt64 = 0
    public var events: Int64 = 0
    public var metadataEvents: Int64 = 0
    public var unknownBytes: Int64 = 0
    public var processCount: Int64 = 0
    public var fileCount: Int64 = 0
    public var first: Date?
    public var last: Date?
    public init() {}
}

public struct DiskTraceRank: Identifiable, Sendable {
    public var id: String
    public var name: String
    public var readBytes: UInt64
    public var writeBytes: UInt64
    public var events: Int64
    public var processes: Int64
    public var first: Date
    public var last: Date
    public var directReadBytes: UInt64 = 0
    public var directWriteBytes: UInt64 = 0
    public var totalBytes: UInt64 {
        let sum = readBytes.addingReportingOverflow(writeBytes)
        return sum.overflow ? UInt64.max : sum.partialValue
    }
}

public struct DiskTracePoint: Identifiable, Codable, Sendable {
    public var second: Int64
    public var readBytes: UInt64
    public var writeBytes: UInt64
    public var events: Int64
    public var id: Int64 { second }
    public var date: Date { Date(timeIntervalSince1970: Double(second)) }
}

public struct DiskTraceQuality: Identifiable, Codable, Sendable {
    public var reason: String
    public var count: Int64
    public var first: Date
    public var last: Date
    public var id: String { reason }
}

public struct DiskTraceReport: Codable, Sendable {
    public var schemaVersion = 1
    public var id: UUID
    public var target: DiskTraceTarget
    public var startedAt: Date
    public var endedAt: Date?
    public var snapshotAt: Date
    public var endReason: String?
    public var totals: DiskTraceTotals
    public init(id: UUID, target: DiskTraceTarget, startedAt: Date) {
        self.id = id; self.target = target; self.startedAt = startedAt
        snapshotAt = startedAt; totals = DiskTraceTotals()
    }
}

public enum DiskTraceError: Error, Sendable { case database(String), storageLimit, invalidReport, unsupportedVersion }


public struct DiskTraceAnalysisRequest: Sendable {
    public var query: DiskTraceQuery
    public var dimension: DiskTraceQuery.Dimension?
    public var parent: String?
    public var direct = false
    public var children: [String:Int] = [:]
    public var includeEvents = false
    public var includeOverview = false
    public var includeDevice = false
    public var includeDetails = false
    public init(query:DiskTraceQuery) { self.query = query }
}

public struct DiskTraceAnalysis: Sendable {
    public var totals = DiskTraceTotals()
    public var points: [DiskTracePoint] = []
    public var devicePoints: [DiskTracePoint] = []
    public var rows: [DiskTraceRank] = []
    public var children: [String:[DiskTraceRank]] = [:]
    public var events: [DiskTraceEvent] = []
    public var quality: [DiskTraceQuality] = []
    public var readDirectories: [DiskTraceRank] = []
    public var writeDirectories: [DiskTraceRank] = []
    public var readProcesses: [DiskTraceRank] = []
    public var writeProcesses: [DiskTraceRank] = []
    public var detailDirectories: [DiskTraceRank] = []
    public var detailProcesses: [DiskTraceRank] = []
    public var detailFiles: [DiskTraceRank] = []
}
