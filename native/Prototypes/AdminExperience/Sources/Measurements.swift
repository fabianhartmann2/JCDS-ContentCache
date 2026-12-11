import Foundation

enum TimeRange: String, CaseIterable, Identifiable {
    case hour = "1 Std."
    case sixHours = "6 Std."
    case day = "24 Std."

    var id: Self { self }

    var hours: Int {
        switch self {
        case .hour: 1
        case .sixHours: 6
        case .day: 24
        }
    }

    var resultMinutes: Int {
        switch self {
        case .hour: 5
        case .sixHours: 15
        case .day: 60
        }
    }

    var axisHours: Int {
        switch self {
        case .hour: 1
        case .sixHours: 1
        case .day: 4
        }
    }
}

enum FeedState: String {
    case live = "Bereit"
    case offline = "Helper nicht erreichbar"
    case loading = "Messwerte werden geladen"
    case empty = "Noch keine Messwerte"
}

struct Counters {
    var peak = 0
    var timeouts = 0
    var queueRejections = 0
    var admissions = 0
    var waitMilliseconds = 0
    var storageRejections = 0
    var completed = 0
    var failed = 0

    var meanWait: Double? {
        guard admissions > 0 else { return nil }
        return Double(waitMilliseconds) / Double(admissions) / 1000
    }
}

struct Sample: Identifiable {
    let time: Date
    let active: Int
    let queued: Int
    let availableGiB: Double
    let completed: Int
    let failed: Int
    let totals: Counters

    var id: Date { time }
}

struct DemoFeed {
    static let standard = DemoFeed()
    static let now = Date(timeIntervalSince1970: 1_796_728_200)

    static let fillLimit = 6
    static let minimumFreeGiB = 1

    let samples: [Sample]

    init() {
        var totals = Counters()
        samples = (0...288).map { index in
            let hour = Double(index) / 12
            let firstWave = 4.4 * exp(-pow((hour - 21.15) / 0.95, 2))
            let secondWave = 3.8 * exp(-pow((hour - 23.40) / 0.60, 2))
            let traffic = firstWave + secondWave
            let shift = (5 * index + 3) % 11
            let active = min(Self.fillLimit, Int(1.6 + traffic + Double(shift) / 6))
            let queued = max(0, Int((traffic - 2.0) * 2.2) + (index % 3) - 1)
            let completed = max(0, Int(traffic * 1.8) + index % 4 - 1)
            let failed = index % 29 == 0 || (traffic > 3 && index % 13 == 0) ? 1 : 0
            totals.peak = max(totals.peak, queued)
            totals.completed += completed
            totals.failed += failed
            totals.admissions += queued
            totals.waitMilliseconds += queued * (360 + (index * 193 % 2800))
            totals.timeouts += queued > 3 && index % 13 == 0 ? 1 : 0
            totals.queueRejections += queued > 3 && index % 17 == 0 ? 1 : 0
            totals.storageRejections += index == 38 ? 1 : 0
            let afterCleanup = index < 168 ? 0.0 : 13.0
            let availableGiB = 153.6 + afterCleanup - Double(totals.completed) * 0.185
            return Sample(
                time: Self.now.addingTimeInterval(Double(index - 288) * 300),
                active: active, queued: queued, availableGiB: availableGiB,
                completed: completed, failed: failed, totals: totals
            )
        }
    }

    func samples(in range: TimeRange) -> [Sample] {
        Array(samples.suffix(range.hours * 12 + 1))
    }

    static func resultIntervals(in samples: [Sample], range: TimeRange) -> [Sample] {
        let readings = samples.dropFirst()
        let bucketSize = range.resultMinutes / 5
        return stride(from: readings.startIndex, to: readings.endIndex, by: bucketSize).map { start in
            let end = min(start + bucketSize, readings.endIndex)
            let bucket = readings[start..<end]
            let last = readings[end - 1]
            return Sample(
                time: last.time, active: last.active, queued: last.queued, availableGiB: last.availableGiB,
                completed: bucket.reduce(0) { $0 + $1.completed },
                failed: bucket.reduce(0) { $0 + $1.failed }, totals: last.totals
            )
        }
    }
}

extension FormatStyle where Self == Date.FormatStyle {
    static var monitorTime: Date.FormatStyle { .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits) }
}
