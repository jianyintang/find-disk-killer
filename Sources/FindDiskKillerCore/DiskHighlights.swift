import Foundation

public enum DiskRanking: CaseIterable, Sendable {
    case writes, reads, sustainedWrites
}

public struct DiskHighlight: Identifiable, Sendable, Equatable {
    public var id: Date { start }
    public let start: Date
    public let end: Date
    public let span: ClosedRange<Int>
    public let bytes: UInt64
    public let share: Double
}

public struct DiskHighlights: Sendable {
    public let rows: [DiskHighlight]
    public let qualified: Int
    public let expected: Int
    public let hasActivity: Bool
    public let threshold: UInt64?
    public let windowSeconds: Int
}

public struct DiskComparison: Sendable, Identifiable {
    public var id: String { device.id }
    public let device: ReviewDevice
    public let read: UInt64?
    public let write: UInt64?
}

extension DiskInterval {
    var qualifies: Bool {
        let width = end.timeIntervalSince(start)
        guard reconciled, width > 0, let observedSeconds else { return false }
        return (width * 0.95 ... width * 1.05).contains(observedSeconds)
    }
}

extension DiskReview {
    // Rebuild only complete, aligned cells. Preserve original indices for chart
    // selection and for querying app rows at their actual stored resolution.
    private struct Cell {
        let start: Date
        let end: Date
        let span: ClosedRange<Int>
        let bytes: UInt64
    }

    public func highlights(for device: String?, range: DiskReviewRange, ranking: DiskRanking) throws -> DiskHighlights {
        let input = intervals(for: device)
        let step = range.step
        let count = range == .today ? 5 : (range == .week ? 4 : 1)
        let lower = range.start(endingAt: end)
        let expected = max(0, Int(floor(end.timeIntervalSince1970 / Double(step))
                                  - ceil(lower.timeIntervalSince1970 / Double(step))))
        var cells: [Cell] = []
        var i = 0
        var total = 0.0
        while i < input.count, range.isHistory {
            try Task.checkCancellation()
            let first = i, start = input[i].start
            guard start >= lower, start.timeIntervalSince1970.truncatingRemainder(dividingBy: Double(step)) == 0 else {
                i += 1
                continue
            }
            let limit = start.addingTimeInterval(Double(step))
            var cursor = start, amount: UInt64 = 0
            while i < input.count, input[i].start == cursor, input[i].end <= limit, input[i].qualifies {
                let row = input[i]
                amount += min(UInt64.max - amount, ranking == .reads ? row.read : row.write)
                cursor = row.end
                i += 1
            }
            guard cursor == limit, limit <= end else { i = max(first + 1, i); continue }
            cells.append(Cell(start: start, end: cursor, span: first...(i - 1), bytes: amount))
            total += Double(amount)
        }
        var threshold: UInt64?
        var candidates: [DiskHighlight] = []
        func append(_ first: Int, _ last: Int, _ bytes: UInt64) {
            guard bytes > 0 else { return }
            let left = cells[first], right = cells[last]
            candidates.append(DiskHighlight(start: left.start, end: right.end,
                span: left.span.lowerBound...right.span.upperBound, bytes: bytes, share: Double(bytes) / total))
        }
        if ranking == .sustainedWrites {
            let values = cells.map(\.bytes).filter { $0 > 0 }.sorted()
            if cells.count >= 8, !values.isEmpty {
                let cutoff = values[(values.count * 3 - 1) / 4]
                threshold = cutoff
                var j = 0
                while j < cells.count {
                    try Task.checkCancellation()
                    guard cells[j].bytes >= cutoff else { j += 1; continue }
                    let first = j
                    var sum: UInt64 = 0
                    while j < cells.count, cells[j].bytes >= cutoff, j == first || cells[j - 1].end == cells[j].start {
                        sum += min(UInt64.max - sum, cells[j].bytes)
                        j += 1
                    }
                    if j - first >= 3 { append(first, j - 1, sum) }
                }
            }
        } else if cells.count >= count {
            for first in 0...(cells.count - count) {
                let last = first + count - 1
                guard cells[last].end.timeIntervalSince(cells[first].start) == Double(step * count) else { continue }
                append(first, last, cells[first...last].reduce(UInt64(0)) { $0 + min(UInt64.max - $0, $1.bytes) })
            }
        }
        try Task.checkCancellation()
        candidates.sort { a, b in
            if ranking == .sustainedWrites {
                let x = a.end.timeIntervalSince(a.start), y = b.end.timeIntervalSince(b.start)
                if x != y { return x > y }
            }
            return a.bytes == b.bytes ? a.start < b.start : a.bytes > b.bytes
        }
        var chosen: [DiskHighlight] = []
        for item in candidates where !chosen.contains(where: { $0.span.overlaps(item.span) }) {
            chosen.append(item)
            if chosen.count == 5 { break }
        }
        return DiskHighlights(rows: chosen, qualified: cells.count, expected: expected, hasActivity: total > 0,
                              threshold: threshold, windowSeconds: step * (ranking == .sustainedWrites ? 3 : count))
    }

    public func compare(_ selected: ArraySlice<DiskInterval>, historical: Bool) throws -> [DiskComparison] {
        guard let first = selected.first else { return [] }
        var previous = first.start
        let continuous = selected.allSatisfy { row in
            defer { previous = row.end }
            return row.start == previous && (!historical || row.qualifies)
        }
        return try devices.map { device in
            try Task.checkCancellation()
            let rows = intervals(for: device.id)
            var lo = 0, hi = rows.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if rows[mid].start < first.start { lo = mid + 1 } else { hi = mid }
            }
            var read: UInt64 = 0, write: UInt64 = 0
            for row in selected {
                guard continuous, lo < rows.count, rows[lo].start == row.start, rows[lo].end == row.end,
                      !historical || rows[lo].qualifies else {
                    return DiskComparison(device: device, read: nil, write: nil)
                }
                read += min(UInt64.max - read, rows[lo].read)
                write += min(UInt64.max - write, rows[lo].write)
                lo += 1
            }
            return DiskComparison(device: device, read: read, write: write)
        }
    }
}
