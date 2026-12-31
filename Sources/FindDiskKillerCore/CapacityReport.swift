import Foundation

public enum CapacityRange: CaseIterable, Sendable {
    case day, week, month, year

    public func start(endingAt now: Date) -> Date {
        switch self {
        case .day: now.addingTimeInterval(-86400)
        case .week: HistoryRetention.sevenDays.cutoffDate(now: now)
        case .month: HistoryRetention.thirtyDays.cutoffDate(now: now)
        case .year: HistoryRetention.oneYear.cutoffDate(now: now)
        }
    }
}

public struct CapacityPool: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let scope: CapacityScope
    public let startup: Bool
    public let lastSeen: Date
}

public struct CapacityBucket: Sendable {
    let segment: Int64
    public let total: Int64
    public let first, last: Int64
    public let firstFree, lastFree, minimum, maximum: Int64
    public let samples: Int
    public var start: Date { Date(timeIntervalSince1970: Double(first)) }
    public var end: Date { Date(timeIntervalSince1970: Double(last)) }
    public var used: Int64 { total - lastFree }
    public var fraction: Double { Double(used) / Double(total) }

    var valid: Bool {
        first >= 0 && first <= last && last - first < 3600 && total > 0
            && (1...3600).contains(samples) && minimum >= 0 && maximum <= total
            && minimum <= min(firstFree, lastFree) && maximum >= max(firstFree, lastFree)
    }

    public func follows(_ prior: Self) -> Bool {
        prior.segment == segment && prior.total == total && (1...390).contains(first - prior.last)
    }
}

public struct CapacityActivity: Sendable {
    public let start, end: Date?
    public let comparison: [DiskComparison]
    public let writers: [ConcurrentWriter]
}

public struct CapacityChange: Identifiable, Sendable {
    public let span: ClosedRange<Int>
    public let growth: Int64
    public var id: Int { span.upperBound }
}

public struct CapacityReport: Sendable {
    public let pools: [CapacityPool]
    public let selected: CapacityPool?
    public let range: CapacityRange
    public let now: Date
    public let rows: [CapacityBucket]
    public let minimumFree: Int64?
    public let peakUtilization: Double?
    public let sampleCount: Int
    public let largestDay: Int64?
    public let dailyGrowth: Int64?
    public let forecastDays: Int?
    public let changes: [CapacityChange]
    private let resizes: [Int]
    private let breaks: [Int]

    init(pools: [CapacityPool], selected: CapacityPool?, range: CapacityRange, now: Date, rows: [CapacityBucket]) {
        self.pools = pools
        self.selected = selected
        self.range = range
        self.now = now
        self.rows = rows
        minimumFree = rows.lazy.map(\.minimum).min()
        peakUtilization = rows.lazy.map { Double($0.total - $0.minimum) / Double($0.total) }.max()
        sampleCount = rows.reduce(0) { $0 + $1.samples }
        var changes: [CapacityChange] = [], resizes: [Int] = [], breaks: [Int] = []
        var resizeCount = 0, breakCount = 0
        for (i, row) in rows.enumerated() {
            let continuous = i > 0 && row.follows(rows[i - 1])
            if i > 0 && !continuous { breakCount += 1 }
            if i > 0 && row.total != rows[i - 1].total { resizeCount += 1 }
            resizes.append(resizeCount)
            breaks.append(breakCount)
            // A large change may straddle an hourly boundary. Compare the same
            // endpoints the user will see when they select the highlighted span.
            let inside = row.firstFree - row.lastFree
            var change = CapacityChange(span: i...i, growth: inside)
            if continuous {
                let previous = rows[i - 1]
                let boundary = previous.lastFree - row.firstFree
                let combined = previous.firstFree - row.lastFree
                if boundary.magnitude > inside.magnitude && combined.magnitude > inside.magnitude {
                    change = CapacityChange(span: (i - 1)...i, growth: combined)
                }
            }
            guard change.growth != 0 else { continue }
            let index = changes.firstIndex { $0.growth.magnitude < change.growth.magnitude } ?? changes.count
            if index < 5 {
                changes.insert(change, at: index)
                if changes.count > 5 { changes.removeLast() }
            }
        }
        self.changes = changes
        self.breaks = breaks
        self.resizes = resizes
        let days = Self.completeDays(rows)
        largestDay = days.map(\.growth).filter { $0 > 0 }.max()
        if let first = rows.first, let last = rows.last, last.last - first.first >= 82_800, resizeCount == 0,
           Double(sampleCount) * 300 >= Double(last.last - first.first) * 0.8 {
            let elapsed = Double(last.last - first.first) / 86_400
            dailyGrowth = Int64(exactly: (Double(first.firstFree - last.lastFree) / elapsed).rounded())
        } else { dailyGrowth = nil }
        forecastDays = Self.forecast(days, rows: rows, now: now)
    }

    public func growth(in span: ClosedRange<Int>) -> Int64? {
        guard rows.indices.contains(span.lowerBound), rows.indices.contains(span.upperBound),
              resizes[span.lowerBound] == resizes[span.upperBound], rows[span.lowerBound].first < rows[span.upperBound].last
        else { return nil }
        return rows[span.lowerBound].firstFree - rows[span.upperBound].lastFree
    }

    public func hasGap(in span: ClosedRange<Int>) -> Bool { breaks[span.lowerBound] != breaks[span.upperBound] }
    public func resized(in span: ClosedRange<Int>) -> Bool { resizes[span.lowerBound] != resizes[span.upperBound] }

    private struct Day {
        let start: Date
        let growth: Int64
        let total: Int64
        let firstFree: Int64
    }

    private static func completeDays(_ rows: [CapacityBucket]) -> [Day] {
        let calendar = Calendar.current
        var result: [Day] = []
        var i = 0
        while i < rows.count {
            let first = rows[i]
            guard let day = calendar.dateInterval(of: .day, for: first.start) else { break }
            var valid = first.start.timeIntervalSince(day.start) < 900
            var samples = 0
            repeat {
                if rows[i].total != first.total || rows[i].end >= day.end { valid = false }
                samples += rows[i].samples
                i += 1
            } while i < rows.count && rows[i].start < day.end
            let last = rows[i - 1]
            if valid, day.end.timeIntervalSince(last.end) <= 900, Double(samples) * 300 >= day.duration * 0.8 {
                result.append(.init(start: day.start, growth: first.firstFree - last.lastFree,
                                    total: first.total, firstFree: first.firstFree))
            }
        }
        return result
    }

    /// Require two weeks of recent, consistent daily endpoints. A one-off
    /// cleanup or a day with only a few observations cannot drive an ETA.
    private static func forecast(_ days: [Day], rows: [CapacityBucket], now: Date) -> Int? {
        guard let latest = rows.last, now.timeIntervalSince(latest.end) <= 600, latest.lastFree > 0 else { return nil }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let partial = rows.suffix(from: rows.firstIndex { $0.start >= today } ?? rows.endIndex)
        guard let morning = partial.first, morning.start.timeIntervalSince(today) < 900,
              partial.allSatisfy({ $0.total == latest.total }) else { return nil }
        var nextFree = morning.firstFree
        var deltas: [Double] = []
        for day in days.reversed().prefix(30) {
            guard day.total == latest.total,
                  calendar.date(byAdding: .day, value: -deltas.count - 1, to: today) == day.start else { break }
            // Include the change over midnight. Ignoring it can hide a large cleanup.
            deltas.append(Double(day.firstFree - nextFree))
            nextFree = day.firstFree
        }
        guard deltas.count >= 14 else { return nil }
        let mean = deltas.reduce(0, +) / Double(deltas.count)
        guard mean > 0, deltas.allSatisfy({ abs($0 - mean) <= mean * 0.75 }),
              (-0.75 * mean...1.75 * mean).contains(Double(morning.firstFree - latest.lastFree)) else { return nil }
        let daysLeft = ceil(Double(latest.lastFree) / mean)
        return daysLeft <= 3650 ? Int(daysLeft) : nil
    }
}
