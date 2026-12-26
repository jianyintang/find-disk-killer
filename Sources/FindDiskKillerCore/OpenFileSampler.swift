import CFindDiskKiller
import Darwin
import Foundation

public enum OpenFileAccessMode: String, Sendable {
    case readOnly
    case writeOnly
    case readWrite
    case eventOnly
    case unknown
}

public enum FileDescriptorKind: Equatable, Sendable {
    case vnode
    case nonVnode
    case unavailable
}

public enum FileDescriptorInspector {
    public static func kind(
        process: ProcessSession,
        fileDescriptor: Int32
    ) -> FileDescriptorKind {
        switch dm_file_descriptor_kind(
            process.pid,
            process.startAbstime,
            fileDescriptor
        ) {
        case 1: .vnode
        case 0: .nonVnode
        default: .unavailable
        }
    }
}

public struct OpenFileRecord: Identifiable, Sendable {
    public let pid: Int32
    public let fileDescriptor: Int32
    public let device: UInt32
    public let inode: UInt64
    public let path: String
    public let fileSize: Int64
    public let linkCount: UInt16
    public let allocatedBytes: UInt64?
    public let vnodeType: Int32
    public let accessMode: OpenFileAccessMode

    public var id: String {
        "\(pid):\(fileDescriptor):\(device):\(inode)"
    }

    public var isDirectory: Bool { vnodeType == 2 }
}

public enum OpenFileSnapshotState: Equatable, Sendable {
    case complete
    case partial
    case processEnded
    case unavailable
}

public struct OpenFileSnapshot: Sendable {
    public let capturedAt: Date
    public let records: [OpenFileRecord]
    public let state: OpenFileSnapshotState
    public let observedVnodeCount: Int
    public let unreadableCount: Int
    public let sampledProcessCount: Int
    public let requestedProcessCount: Int
    public let permissionLimited: Bool
    public let budgetLimited: Bool

    public init(
        capturedAt: Date,
        records: [OpenFileRecord],
        state: OpenFileSnapshotState,
        observedVnodeCount: Int,
        unreadableCount: Int,
        sampledProcessCount: Int,
        requestedProcessCount: Int,
        permissionLimited: Bool,
        budgetLimited: Bool
    ) {
        self.capturedAt = capturedAt
        self.records = records
        self.state = state
        self.observedVnodeCount = observedVnodeCount
        self.unreadableCount = unreadableCount
        self.sampledProcessCount = sampledProcessCount
        self.requestedProcessCount = requestedProcessCount
        self.permissionLimited = permissionLimited
        self.budgetLimited = budgetLimited
    }
}

public actor OpenFileSampler {
    public static let shared = OpenFileSampler()

    public struct Budget: Sendable {
        public let maximumProcesses: Int
        public let maximumFilesPerProcess: Int
        public let maximumDuration: Duration

        public init(
            maximumProcesses: Int = 32,
            maximumFilesPerProcess: Int = 512,
            maximumDuration: Duration = .milliseconds(250)
        ) {
            self.maximumProcesses = min(max(0, maximumProcesses), 4_096)
            self.maximumFilesPerProcess = min(max(1, maximumFilesPerProcess), 8_192)
            self.maximumDuration = max(.zero, maximumDuration)
        }
    }

    private let budget: Budget

    public init(budget: Budget = Budget()) {
        self.budget = budget
    }

    public func sample(sessions: [ProcessSession]) -> OpenFileSnapshot {
        collect(sessions: sessions, unlinkedOnly: false)
    }

    public func inspectDeletedFiles(sessions: [ProcessSession]) throws -> DeletedFileReport {
        try Task.checkCancellation()
        let snapshot = collect(sessions: sessions, unlinkedOnly: true)
        try Task.checkCancellation()
        return DeletedFileReport(snapshot: snapshot)
    }

    private func collect(sessions: [ProcessSession], unlinkedOnly: Bool) -> OpenFileSnapshot {
        let clock = ContinuousClock()
        let started = clock.now
        let selectedSessions = Array(sessions.prefix(budget.maximumProcesses))
        var records: [OpenFileRecord] = []
        var observedVnodes = 0
        var unreadable = 0
        var sampledProcesses = 0
        var endedProcesses = 0
        var permissionLimited = false
        var budgetLimited = sessions.count > selectedSessions.count

        for session in selectedSessions {
            if Task.isCancelled || started.duration(to: clock.now) >= budget.maximumDuration {
                budgetLimited = true
                break
            }

            var buffer = Array(
                repeating: DMOpenFile(),
                count: budget.maximumFilesPerProcess
            )
            var vnodeCount: Int32 = 0
            var unreadableCount: Int32 = 0
            var processBudgetExhausted: Int32 = 0
            var errorCode: Int32 = 0
            let elapsed = started.duration(to: clock.now)
            let remaining = budget.maximumDuration - elapsed
            let parts = remaining.components
            let remainingNanoseconds = UInt64(max(0, parts.seconds)) * 1_000_000_000
                + UInt64(max(0, parts.attoseconds / 1_000_000_000))
            guard remainingNanoseconds > 0 else { budgetLimited = true; break }
            let count = Int(dm_collect_open_files(
                session.pid,
                session.startAbstime,
                &buffer,
                Int32(buffer.count),
                remainingNanoseconds,
                &vnodeCount,
                &unreadableCount,
                &processBudgetExhausted,
                &errorCode
            ))
            guard count >= 0 else {
                if errorCode == ESRCH { endedProcesses += 1 }
                if errorCode == EPERM || errorCode == EACCES { permissionLimited = true }
                continue
            }

            sampledProcesses += 1
            observedVnodes += Int(vnodeCount)
            unreadable += Int(unreadableCount)
            if processBudgetExhausted != 0 { budgetLimited = true }
            for raw in buffer.prefix(count) {
                if unlinkedOnly {
                    guard raw.vnode_type == 1, raw.link_count == 0 else { continue }
                    guard raw.inode != 0 else { unreadable += 1; continue }
                } else if raw.path.0 == 0 {
                    unreadable += 1
                    continue
                }
                records.append(Self.record(from: raw))
            }
            if Task.isCancelled || started.duration(to: clock.now) >= budget.maximumDuration {
                budgetLimited = true
                break
            }
        }

        let state: OpenFileSnapshotState
        if sampledProcesses == 0, endedProcesses == selectedSessions.count, !selectedSessions.isEmpty {
            state = .processEnded
        } else if sampledProcesses == 0 {
            state = .unavailable
        } else if permissionLimited || budgetLimited || unreadable > 0
                    || sampledProcesses < sessions.count {
            state = .partial
        } else {
            state = .complete
        }

        return OpenFileSnapshot(
            capturedAt: Date(),
            records: unlinkedOnly ? records : records.sorted {
                $0.path.localizedStandardCompare($1.path) == .orderedAscending
            },
            state: state,
            observedVnodeCount: observedVnodes,
            unreadableCount: unreadable,
            sampledProcessCount: sampledProcesses,
            requestedProcessCount: sessions.count,
            permissionLimited: permissionLimited,
            budgetLimited: budgetLimited
        )
    }

    private static func record(from raw: DMOpenFile) -> OpenFileRecord {
        var raw = raw
        return OpenFileRecord(
            pid: raw.pid,
            fileDescriptor: raw.fd,
            device: raw.device,
            inode: raw.inode,
            path: decodeOpenFilePath(&raw.path),
            fileSize: raw.file_size,
            linkCount: raw.link_count,
            allocatedBytes: raw.file_blocks >= 0 && UInt64(raw.file_blocks) <= UInt64.max / 512
                ? UInt64(raw.file_blocks) * 512 : nil,
            vnodeType: raw.vnode_type,
            accessMode: accessMode(for: raw.open_flags)
        )
    }

    private static func accessMode(for flags: UInt32) -> OpenFileAccessMode {
        if flags & UInt32(O_EVTONLY) != 0 { return .eventOnly }
        let hasRead = flags & 0x0000_0001 != 0 // FREAD in sys/fcntl.h
        let hasWrite = flags & 0x0000_0002 != 0 // FWRITE in sys/fcntl.h
        if hasRead && hasWrite { return .readWrite }
        if hasRead { return .readOnly }
        if hasWrite { return .writeOnly }
        return .unknown
    }
}

private func decodeOpenFilePath<T>(_ value: inout T) -> String {
    withUnsafeBytes(of: &value) { rawBuffer in
        let bytes = rawBuffer.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public struct DeletedFileReport: Sendable {
    public struct File: Identifiable, Sendable {
        public struct ID: Hashable, Sendable {
            public let device: UInt32
            public let inode: UInt64
        }
        public let id: ID
        public let name: String
        public let pids: [Int32]
        public let descriptors: Int
        public let logical: UInt64?
        public let allocated: UInt64?
    }

    public let files: [File]
    public let sampled: Int
    public let requested: Int
    public let capturedAt: Date
    public let state: OpenFileSnapshotState
    public let permissionLimited: Bool
    public let budgetLimited: Bool
    public let logical: UInt64?
    public let allocated: UInt64?

    init(snapshot: OpenFileSnapshot) {
        let grouped = Dictionary(grouping: snapshot.records) { File.ID(device: $0.device, inode: $0.inode) }
        files = grouped.compactMap { id, records -> File? in
            guard let first = records.first else { return nil }
            let stableSize = first.fileSize >= 0 && records.allSatisfy { $0.fileSize == first.fileSize }
            let stableBlocks = records.allSatisfy { $0.allocatedBytes == first.allocatedBytes }
            return File(id: id, name: (first.path as NSString).lastPathComponent,
                        pids: Set(records.map(\.pid)).sorted(), descriptors: records.count,
                        logical: stableSize ? UInt64(first.fileSize) : nil,
                        allocated: stableBlocks ? first.allocatedBytes : nil)
        }.sorted { ($0.allocated ?? 0, $0.id.device, $0.id.inode) > ($1.allocated ?? 0, $1.id.device, $1.id.inode) }
        func total(_ files: [File], _ key: KeyPath<File, UInt64?>) -> UInt64? {
            var sum: UInt64 = 0
            for file in files {
                guard let value = file[keyPath: key], value <= UInt64.max - sum else { return nil }
                sum += value
            }
            return sum
        }
        sampled = snapshot.sampledProcessCount
        requested = snapshot.requestedProcessCount
        capturedAt = snapshot.capturedAt
        permissionLimited = snapshot.permissionLimited
        budgetLimited = snapshot.budgetLimited
        allocated = total(files, \.allocated)
        logical = total(files, \.logical)
        state = snapshot.state == .complete && (allocated == nil || logical == nil) ? .partial : snapshot.state
    }
}
