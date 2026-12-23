import Foundation

public enum TraceHelperProtocolConfiguration {
    public static let version = 8
    public static let machServiceName = "com.jianyintang.FindDiskKiller.TraceHelper.v2"
    public static let helperExecutableName = "com.jianyintang.FindDiskKiller.TraceHelper"
    public static let launchDaemonPlistName =
        "com.jianyintang.FindDiskKiller.TraceHelper.v2.plist"
    public static let legacyLaunchDaemonPlistName =
        "com.jianyintang.FindDiskKiller.TraceHelper.plist"
    public static let minimumDurationSeconds = 10
    public static let maximumDurationSeconds = 3_600
    public static let maximumDrainRecordCount = 2_048
    public static let maximumDrainSourceBytes = 256 * 1_024
    public static let maximumProcessIdentifierCount = 64

    public static func validatedDuration(_ value: Int) -> Int? {
        (minimumDurationSeconds...maximumDurationSeconds).contains(value) ? value : nil
    }

    public static func boundedDrainRecordCount(_ value: Int) -> Int {
        min(max(value, 1), maximumDrainRecordCount)
    }

    public static func validatedProcessIdentifiers(_ values: [NSNumber]) -> [Int32]? {
        guard !values.isEmpty, values.count <= maximumProcessIdentifierCount else { return nil }
        var identifiers: [Int32] = []
        var seen: Set<Int32> = []
        for value in values {
            let raw = value.int64Value
            guard raw > 0, raw <= Int64(Int32.max) else { return nil }
            let identifier = Int32(raw)
            if seen.insert(identifier).inserted {
                identifiers.append(identifier)
            }
        }
        return identifiers.isEmpty ? nil : identifiers
    }

    public static let appCodeSigningRequirement = """
    anchor apple generic and identifier "com.jianyintang.FindDiskKiller" and \
    certificate leaf[subject.OU] = "Y3A8BJ4475"
    """

    public static let helperCodeSigningRequirement = """
    anchor apple generic and identifier "com.jianyintang.FindDiskKiller.TraceHelper.v2" and \
    certificate leaf[subject.OU] = "Y3A8BJ4475"
    """
}

public struct TraceHelperProcessIdentity: Codable, Equatable, Sendable {
    public let pid: Int32
    public let startAbstime: UInt64
    public let displayName: String

    public init(pid: Int32, startAbstime: UInt64, displayName: String) {
        self.pid = pid
        self.startAbstime = startAbstime
        self.displayName = displayName
    }
}

public struct TraceHelperRecord: Codable, Equatable, Sendable {
    public let line: String
    public let process: TraceHelperProcessIdentity?

    public init(line: String, process: TraceHelperProcessIdentity?) {
        self.line = line
        self.process = process
    }
}

/// The report already ignores these non-analysis operations in its parser.
/// Apply the same allowlist before transport, without sampling analyzed calls.
public enum DiskTraceRecordSelection {
    private static let operations: Set<String> = [
        "read","pread","readv","preadv","read_nocancel","pread_nocancel","readv_nocancel","preadv_nocancel",
        "write","pwrite","writev","pwritev","write_nocancel","pwrite_nocancel","writev_nocancel","pwritev_nocancel",
        "rddata","rddata_nocancel","wrdata","wrdata_nocancel","rdmeta","wrmeta","rdmetacs","wrmetacs",
        "access","eaccess","faccessat","fsgetpath","getattrlist","getattrlistat","getattrlistbulk",
        "getdirentries","getdirentries64","getxattr","listxattr","lstat","lstat64","open","open_nocancel",
        "openat","openat_nocancel","readlink","readlinkat","searchfs","stat","stat64","statfs",
        "close","close_nocancel"
    ]
    public static func includes(_ line:String) -> Bool {
        let fields = line.split(maxSplits:2,whereSeparator: \Character.isWhitespace)
        guard fields.count == 3, fields[0].first?.isNumber == true else { return true }
        let name = fields[1].drop(while: { !$0.isLetter && !$0.isNumber && $0 != "_" })
        let operation = name.prefix { $0.isLetter || $0.isNumber || $0 == "_" }.lowercased()
        return operations.contains(operation)
    }
}

public struct TraceHelperDrainPayload: Codable, Equatable, Sendable {
    public let records: [TraceHelperRecord]
    public let droppedRecordCount: UInt64
    public let hasMoreRecords: Bool
    public let isFinished: Bool
    public let exitCode: Int32?
    public let stopReason: String?
    public let captureEndedAt: Date?
    public let excludedOperationCount: UInt64?

    public init(
        records: [TraceHelperRecord],
        droppedRecordCount: UInt64,
        hasMoreRecords: Bool = false,
        isFinished: Bool,
        exitCode: Int32?,
        stopReason: String? = nil,
        captureEndedAt: Date? = nil,
        excludedOperationCount: UInt64? = nil
    ) {
        self.records = records
        self.droppedRecordCount = droppedRecordCount
        self.hasMoreRecords = hasMoreRecords
        self.isFinished = isFinished
        self.exitCode = exitCode
        self.stopReason = stopReason
        self.captureEndedAt = captureEndedAt
        self.excludedOperationCount = excludedOperationCount
    }
}

@objc(FindDiskKillerTraceHelperXPCProtocol)
public protocol TraceHelperXPCProtocol {
    func ping(
        clientProtocolVersion: NSNumber,
        withReply reply: @escaping (NSNumber, NSString) -> Void
    )

    func startTrace(
        maximumDurationSeconds: NSNumber,
        processIdentifiers: NSArray,
        withReply reply: @escaping (NSString, NSString) -> Void
    )

    func startSystemTrace(
        maximumDurationSeconds: NSNumber,
        withReply reply: @escaping (NSString, NSString) -> Void
    )

    func drainTrace(
        sessionID: NSString,
        maximumRecordCount: NSNumber,
        withReply reply: @escaping (NSData, NSString) -> Void
    )

    func finishTrace(
        sessionID: NSString,
        withReply reply: @escaping (NSString) -> Void
    )

    func stopTrace(
        sessionID: NSString,
        withReply reply: @escaping (NSString) -> Void
    )
}
