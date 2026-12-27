import Foundation

public struct VolumeSample: Sendable {
    public struct Identity: Hashable, Sendable {
        let driver: UInt64
        let media: UInt64
        let mount: UInt64
    }
    let identity: Identity
    let name: String
    let bsdName: String
    let isAPFS: Bool
    let available: Int64
    let blockWrites: Int64?
    let metadataWrites: Int64?
}

public struct SpaceInterval: Sendable {
    public let disk: DiskInterval
    public let before: Int64
    public let after: Int64
    public let blockWrites: UInt64?
    public let metadataWrites: UInt64?

    init(disk: DiskInterval, previous: VolumeSample, current: VolumeSample) {
        func delta(_ a: Int64?, _ b: Int64?) -> UInt64? {
            guard let a, let b, a >= 0, b >= a else { return nil }
            return UInt64(b - a)
        }
        self.disk = disk
        before = previous.available
        after = current.available
        blockWrites = delta(previous.blockWrites, current.blockWrites)
        metadataWrites = delta(previous.metadataWrites, current.metadataWrites)
    }
}

public struct SpaceSummary: Sendable {
    public let change: Int64
    public let drawdown: Int64
    public let recovery: Int64
    public let blockWrites: UInt64?
    public let metadataWrites: UInt64?
}

public struct VolumeSeries: Identifiable, Sendable {
    public let id: VolumeSample.Identity
    public let device: String
    public let name: String
    public let bsdName: String
    public let isAPFS: Bool
    public let rows: [SpaceInterval]

    /// Only aggregate exact, continuous observations. Counter validity is
    /// independent for each APFS field, and independent of available space.
    public func summary(from start: Date, to end: Date) -> SpaceSummary? {
        guard let index = rows.firstIndex(where: { $0.disk.start == start }), start < end else { return nil }
        let initial = rows[index].before
        var previous = initial, peak = initial, trough = initial, drawdown: Int64 = 0, recovery: Int64 = 0
        var cursor = start
        var block: UInt64? = 0, metadata: UInt64? = 0
        func add(_ a: UInt64?, _ b: UInt64?) -> UInt64? {
            guard let a, let b, a <= UInt64.max - b else { return nil }
            return a + b
        }
        for row in rows[index...] {
            guard row.disk.start == cursor, row.before == previous, row.disk.end <= end else { return nil }
            cursor = row.disk.end
            previous = row.after
            peak = max(peak, row.after)
            if peak - row.after > drawdown {
                drawdown = peak - row.after
                trough = row.after
                recovery = 0
            } else if drawdown > 0 {
                recovery = max(recovery, row.after - trough)
            }
            block = add(block, row.blockWrites)
            metadata = add(metadata, row.metadataWrites)
            if cursor == end {
                return SpaceSummary(change: previous - initial, drawdown: drawdown, recovery: recovery,
                                    blockWrites: block, metadataWrites: metadata)
            }
        }
        return nil
    }
}

struct SpaceBuffer {
    private struct Series {
        let device: String
        var sample: VolumeSample
        var rows: [SpaceInterval?] = []
        var head = 0
        var count = 0
        var last = Date.distantPast

        mutating func expire(through cutoff: Date) {
            while count > 0, let first = rows[head], first.disk.end <= cutoff {
                rows[head] = nil
                head = (head + 1) % 600
                count -= 1
            }
        }

        mutating func append(_ interval: SpaceInterval) {
            last = interval.disk.end
            let next = (head + count) % 600
            if next == rows.count { rows.append(interval) }
            else { rows[next] = interval }
            if count == 600 { head = (head + 1) % 600 } else { count += 1 }
        }
    }
    private var series: [VolumeSample.Identity: Series] = [:]
    private var baseline: [VolumeSample.Identity: VolumeSample] = [:]
    private var date: Date?

    mutating func interrupt() { baseline.removeAll(); date = nil }

    mutating func expire(at end: Date) {
        let cutoff = end.addingTimeInterval(-600)
        for id in Array(series.keys) {
            if let last = series[id]?.last, last <= cutoff { series[id] = nil }
            else { series[id]?.expire(through: cutoff) }
        }
        if let date, date <= cutoff { interrupt() }
    }

    mutating func record(_ volumes: [VolumeSample], at end: Date,
                         devices: [UInt64: (String, DiskInterval)]) {
        let current = Dictionary(volumes.prefix(32).map { ($0.identity, $0) }, uniquingKeysWith: { a, _ in a })
        expire(at: end)
        for (id, next) in current {
            guard let (device, disk) = devices[id.driver], disk.start == date, disk.end == end,
                  let prior = baseline[id], prior.bsdName == next.bsdName else { continue }
            if series[id] == nil, series.count >= 32,
               let oldest = series.min(by: { $0.value.last < $1.value.last })?.key { series[oldest] = nil }
            if series[id]?.device != device { series[id] = Series(device: device, sample: next) }
            series[id]?.sample = next
            series[id]?.append(SpaceInterval(disk: disk, previous: prior, current: next))
        }
        baseline = current
        date = end
    }

    func snapshot(since cutoff: Date) -> [VolumeSeries] {
        series.compactMap { id, series -> VolumeSeries? in
            guard series.last > cutoff else { return nil }
            let sample = series.sample
            let ordered = (0..<series.count).compactMap { i -> SpaceInterval? in
                guard let row = series.rows[(series.head + i) % 600], row.disk.end > cutoff else { return nil }
                return row
            }
            return VolumeSeries(id: id, device: series.device, name: sample.name, bsdName: sample.bsdName,
                                isAPFS: sample.isAPFS, rows: ordered)
        }.sorted { ($0.name, $0.bsdName) < ($1.name, $1.bsdName) }
    }
}
