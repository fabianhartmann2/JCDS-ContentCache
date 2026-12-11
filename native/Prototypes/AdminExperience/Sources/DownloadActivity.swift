import Foundation

struct ActiveDownloadCounts {
    var clients: Int
    var jcds: Int
}

struct DownloadActivityInterval: Identifiable {
    let start: Date
    let peak: ActiveDownloadCounts

    var id: Date { start }
}

struct DownloadActivity {
    let interval: DateInterval
    let intervalMinutes: Int
    let current: ActiveDownloadCounts
    let points: [DownloadActivityInterval]

    static func preview(interval: DateInterval, range: ObservationRange) -> Self {
        let minutesPerInterval = switch range {
        case .hour: 1
        case .sixHours: 5
        case .day: 15
        case .week: 60
        case .retained: 1_440
        }
        let minutes = Int(interval.duration / 60)
        var points: [DownloadActivityInterval] = []
        for offset in stride(from: 0, to: minutes, by: minutesPerInterval) {
            var peak = ActiveDownloadCounts(clients: 0, jcds: 0)
            for minute in offset..<min(minutes, offset + minutesPerInterval) {
                let sample = exampleSample(minutesAgo: minutes - minute)
                peak.clients = max(peak.clients, sample.clients)
                peak.jcds = max(peak.jcds, sample.jcds)
            }
            points.append(.init(start: interval.start.addingTimeInterval(Double(offset) * 60), peak: peak))
        }
        return Self(interval: interval, intervalMinutes: minutesPerInterval,
                    current: exampleSample(minutesAgo: 0), points: points)
    }

    // Deterministic preview for quiet periods, staggered updates and several
    // clients sharing the same upstream download.
    private static func exampleSample(minutesAgo: Int) -> ActiveDownloadCounts {
        let day = minutesAgo / 1_440
        let minute = minutesAgo % 1_440
        let rollout = max(0, 17 - abs(minute - (23 + day * 7 % 53)))
        let earlier = max(0, 20 - abs(minute - (274 + day * 41 % 170)))
        let afternoon = max(0, 24 - abs(minute - (620 + day * 19 % 212)))
        let sharedClients = rollout + earlier + afternoon
        let clients = sharedClients + (minute % 23 < 8 ? (minute + day) % 4 : 0)
        let jcds = (rollout > 9 ? 2 : 0) + (earlier > 13 ? 3 : 0) + (afternoon > 14 ? 1 : 0)
        let recentDownload = minutesAgo < 5 ? 1 : 0
        return .init(clients: clients + (recentDownload > 0 ? 3 : 0), jcds: jcds + recentDownload)
    }
}
