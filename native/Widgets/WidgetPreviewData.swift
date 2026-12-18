import Foundation
import PlatformIPC

enum WidgetPreviewData {
    static func sample(_ period: CacheWidgetPeriod, end: Date = .now) -> WidgetSnapshot {
        let intervalMinutes = ObservationResolution.intervalMinutes(hours: period.rawValue)
        let count = period.rawValue * 60 / intervalMinutes
        let start = end.addingTimeInterval(-Double(period.rawValue * 3_600))
        let template = [25, 17, 12, 7, 14, 24, 61, 48, 94, 77, 44, 28]
        let demand = (0..<count).map { index in
            let requests = template[index * template.count / count]
            return DemandInterval(time: start.addingTimeInterval(Double(index * intervalMinutes * 60)),
                                  requests: requests, cacheHits: requests * 83 / 100,
                                  sharedRequests: requests / 20, downloads: requests / 8)
        }
        let total = demand.reduce(0) { $0 + $1.requests }
        let busiest = total * 64 / 100
        let second = total * 23 / 100
        let third = total * 9 / 100
        return WidgetSnapshot(
            interval: DateInterval(start: start, end: end), demandIntervalMinutes: intervalMinutes, demand: demand,
            downloadActivity: .init(intervalMinutes: intervalMinutes, points: demand.map {
                .init(start: $0.time, clients: $0.requests / 4, jcds: $0.downloads / 2)
            }),
            subnets: [.init(prefix: "192.0.2.0/24", requests: busiest), .init(prefix: "198.51.100.0/24", requests: second),
                      .init(prefix: "203.0.113.0/24", requests: third),
                      .init(prefix: "Weitere Netze", requests: total - busiest - second - third)],
            link: .init(id: "en0", label: "Ethernet", megabitsPerSecond: 1_000),
            linkSamples: demand.map { .init(time: $0.time, receive: Double($0.requests * 4), send: Double($0.requests * 10)) },
            dataServed: 92_400_000_000, cachedPackages: 37, cachedBytes: 186_000_000_000,
            pressure: 12, activeClients: 7, activeJCDS: 1
        )
    }
}
