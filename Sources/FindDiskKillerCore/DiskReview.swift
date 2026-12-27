import Foundation

public enum DiskReviewRange: Int, Sendable, CaseIterable {
    case live, tenMinutes, today, week, month

    public var isHistory: Bool { self != .live && self != .tenMinutes }
    public var step: Int {
        switch self {
        case .week: 900
        case .month: 3_600
        default: 60
        }
    }

    public func start(endingAt now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .live: now.addingTimeInterval(-60)
        case .tenMinutes: now.addingTimeInterval(-600)
        case .today: calendar.startOfDay(for: now)
        case .week: HistoryRetention.sevenDays.cutoffDate(now: now, calendar: calendar)
        case .month: HistoryRetention.thirtyDays.cutoffDate(now: now, calendar: calendar)
        }
    }
}

public struct ReviewDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let bsdName: String?
    public let lastSeen: Date
    public init(id: String, name: String, bsdName: String? = nil, lastSeen: Date) {
        self.id = id
        self.name = name
        self.bsdName = bsdName
        self.lastSeen = lastSeen
    }
}

/// Deltas over actual intervals. A missing interval has no sample, including after reset.
public struct DiskInterval: Sendable, Equatable {
    public let start: Date
    public let end: Date
    public let read: UInt64
    public let write: UInt64
    public let operations: UInt64?
    public let readOperations: UInt64?
    public let writeOperations: UInt64?
    /// History records system observation time, never per-device coverage.
    public let observedSeconds: Double?
    public let reconciled: Bool

    public init(start: Date, end: Date, read: UInt64, write: UInt64, operations: UInt64? = nil,
                readOperations: UInt64? = nil, writeOperations: UInt64? = nil,
                observedSeconds: Double? = nil, reconciled: Bool = true) {
        self.start = start
        self.end = end
        self.read = read
        self.write = write
        self.readOperations = readOperations
        self.writeOperations = writeOperations
        if let readOperations, let writeOperations {
            self.operations = readOperations + min(writeOperations, UInt64.max - readOperations)
        } else { self.operations = operations }
        self.observedSeconds = observedSeconds
        self.reconciled = reconciled
    }
}

public struct DiskReview: Sendable {
    public let devices: [ReviewDevice]
    public let totals: [DiskInterval]
    public let samples: [String: [DiskInterval]]
    public let end: Date
    public let unresolved: Int
    public let volumes: [VolumeSeries]

    public init(devices: [ReviewDevice], totals: [DiskInterval], samples: [String: [DiskInterval]],
                end: Date, unresolved: Int = 0, volumes: [VolumeSeries] = []) {
        self.volumes = volumes
        self.devices = devices
        self.totals = totals
        self.samples = samples
        self.end = end
        self.unresolved = unresolved
    }

    public func intervals(for device: String?) -> [DiskInterval] {
        guard let device else { return totals }
        return samples[device] ?? []
    }
}

public struct ConcurrentWriter: Sendable, Identifiable {
    public let id: String
    public let name: String
    public let bytes: UInt64

    static func leaders(_ totals: [String: (String, UInt64)]) -> [Self] {
        totals.compactMap { key, value -> Self? in
            guard value.1 > 0 else { return nil }
            return Self(id: key, name: value.0, bytes: value.1)
        }.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }.prefix(3).map { $0 }
    }
}

/// Bounded live storage. Only copy out an ordered array when the review is visible.
struct DiskReviewBuffer {
    private struct Ring {
        var rows: [DiskInterval] = []
        var head = 0
        mutating func append(_ row: DiskInterval) {
            if rows.count < 600 { rows.append(row) }
            else { rows[head] = row; head = (head + 1) % 600 }
        }
        func values(after cutoff: Date) -> [DiskInterval] {
            var result: [DiskInterval] = []
            result.reserveCapacity(rows.count)
            for i in rows.indices {
                let row = rows[(head + i) % rows.count]
                if row.end > cutoff { result.append(row) }
            }
            return result
        }
    }
    private var all = Ring()
    private var series: [String: Ring] = [:]
    private var devices: [String: ReviewDevice] = [:]

    mutating func append(_ row: DiskInterval, for device: ReviewDevice? = nil) {
        guard let device else { all.append(row); return }
        if devices[device.id] == nil, devices.count >= 32,
           let oldest = devices.values.min(by: { $0.lastSeen < $1.lastSeen }) {
            series[oldest.id] = nil
            devices[oldest.id] = nil
        }
        devices[device.id] = device
        series[device.id, default: Ring()].append(row)
    }

    func snapshot(since cutoff: Date, end: Date, volumes: [VolumeSeries] = []) -> DiskReview {
        let visible = devices.values.filter { $0.lastSeen > end.addingTimeInterval(-600) }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        var values: [String: [DiskInterval]] = [:]
        for device in visible { values[device.id] = series[device.id]?.values(after: cutoff) }
        return DiskReview(devices: visible, totals: all.values(after: cutoff), samples: values, end: end, volumes: volumes)
    }
}
