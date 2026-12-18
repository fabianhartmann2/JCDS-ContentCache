import Foundation

/// One source's peak in each epoch second. A transfer that starts and
/// ends in the same second still contributes its peak.
struct DownloadSecondSampler: Sendable {
    struct Peak: Sendable {
        let second: Int64
        let count: Int
    }

    private var second: Int64?
    private var current = 0
    private var peak = 0
    private var completed: [Peak] = []

    mutating func update(_ count: Int, at time: Date) {
        let next = Self.second(at: time)
        let atBoundary = second != next && time.timeIntervalSince1970 == Double(next)
        advance(to: next)
        current = count
        peak = atBoundary ? count : max(peak, count)
    }

    mutating func takeCompleted(at time: Date, includingCurrent: Bool = false) -> [Peak] {
        advance(to: Self.second(at: time))
        if includingCurrent, let second { completed.append(Peak(second: second, count: peak)) }
        let result = completed
        completed = []
        return result
    }

    private mutating func advance(to next: Int64) {
        guard next != second else { return }
        if let second, next > second {
            completed.append(Peak(second: second, count: peak))
            // Allow modest timer jitter. Leave a gap after sleep or a clock jump.
            if next - second <= 5 {
                for elapsed in (second + 1)..<next {
                    completed.append(Peak(second: elapsed, count: current))
                }
            }
        }
        second = next
        peak = current
    }

    private static func second(at time: Date) -> Int64 { Int64(floor(time.timeIntervalSince1970)) }
}
