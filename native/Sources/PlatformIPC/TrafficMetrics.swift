import Foundation

public struct TrafficCounters: Codable, Sendable {
    public var requests = 0
    public var localHits = 0
    public var jcdsFills = 0
    public var inflightFollowers = 0
    public var bytesServed: Int64 = 0
    public var bytesDownloaded: Int64 = 0
    public var requestSecondsTotal = 0.0
    public var requestSecondsMax = 0.0
    public var status2xx = 0
    public var status4xx = 0
    public var status5xx = 0
    public var rangeRequests = 0
    public var failures = 0

    public var hitRatio: Double { requests > 0 ? Double(localHits) / Double(requests) : 0 }
    public var requestSecondsAverage: Double { requests > 0 ? requestSecondsTotal / Double(requests) : 0 }

    public init() {}
}

public struct TrafficBucket: Codable, Sendable {
    public let start: Date
    public var requests = 0
    public var localHits = 0
    public var failures = 0

    public init(start: Date) { self.start = start }
}

public struct GatewayTrafficStatus: Codable, Sendable {
    public let startedAt: Date
    public let observedAt: Date
    public let totals: TrafficCounters
    public let history: [TrafficBucket]
    public let activeDownloads: Int?

    public init(startedAt: Date, observedAt: Date, totals: TrafficCounters, history: [TrafficBucket],
                activeDownloads: Int? = nil) {
        self.startedAt = startedAt
        self.observedAt = observedAt
        self.totals = totals
        self.history = history
        self.activeDownloads = activeDownloads
    }
}

public struct CleanupMetrics: Codable, Sendable {
    public var lastResult = "not_required"
    public var lastCompletedAt: Date?
    public var removedFilesTotal = 0
    public var removedBytesTotal: Int64 = 0

    public init() {}
}
