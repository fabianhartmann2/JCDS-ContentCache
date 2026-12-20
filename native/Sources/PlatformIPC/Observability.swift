import Foundation

public enum PackageOrigin: String, Codable, Sendable {
    case local = "Cache", jcds = "JCDS", shared = "Geteilt"
}

public enum EventKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case request = "Paketabruf", download = "JCDS-Download", network = "Netzwerk", storage = "Speicher", service = "Dienst"
    public var id: Self { self }
}

public enum EventLevel: String, CaseIterable, Identifiable, Codable, Sendable {
    case success = "Info", warning = "Warnung", error = "Fehler"
    public var id: Self { self }
}

public enum UpstreamTransferFailure: String, Codable, Sendable {
    case connection, timeout, http, verification, storage
}

public struct ObservedEvent: Identifiable, Codable, Sendable {
    public let id: String
    public let time: Date
    public let kind: EventKind
    public let level: EventLevel
    public let title: String
    public var filename: String?
    public var subnet: String?
    public var clientIP: String?
    public var origin: PackageOrigin?
    public var servedFrom: PackageOrigin?
    public var status: Int?
    public var method: String?
    public var bytes: Int64?
    public var milliseconds: Int?
    public var note: String?
    public var range: String?
    public var contentRange: String?
    public var clientKind: String?
    public var upstreamMilliseconds: Int?
    public var upstreamStatus: Int?
    public var upstreamFailure: UpstreamTransferFailure?
    public var correlation: String?
    public var incomplete = false
    public var pressure: Int?
    public var incident: LinkIncident?
    public var startedDownload = false
    public var downloadAuthenticationEvent: Bool?
    public var occurrences: Int?

    public init(id: String = UUID().uuidString.lowercased(), time: Date = .now, kind: EventKind, level: EventLevel, title: String) {
        self.id = id
        self.time = time
        self.kind = kind
        self.level = level
        self.title = title
    }

    public func visibleClientIP(debugMode: Bool) -> String? { debugMode ? clientIP : nil }
}

public enum ObservationResolution {
    public static let liveChartSeconds = 300
    public static let detailedRetentionSeconds = 3_600

    public static func intervalMinutes(hours: Int) -> Int {
        hours <= 1 ? 1 : hours <= 6 ? 5 : hours <= 24 ? 15 : hours <= 168 ? 60 : 1_440
    }

    public static func networkIntervalSeconds(hours: Int) -> Int {
        switch hours {
        case ...1: 75
        case ...6: 225
        case ...24: 450
        case ...168: 3_600
        default: 21_600
        }
    }
}

public struct DemandInterval: Identifiable, Codable, Equatable, Sendable {
    public let time: Date
    public let requests: Int
    public let cacheHits: Int
    public let sharedRequests: Int
    public let downloads: Int
    public var id: Date { time }

    public init(time: Date, requests: Int, cacheHits: Int, sharedRequests: Int, downloads: Int) {
        self.time = time
        self.requests = requests
        self.cacheHits = cacheHits
        self.sharedRequests = sharedRequests
        self.downloads = downloads
    }
}

public struct SubnetDemand: Identifiable, Codable, Equatable, Sendable {
    public let prefix: String
    public let requests: Int
    public var id: String { prefix }

    public init(prefix: String, requests: Int) { self.prefix = prefix; self.requests = requests }
}

public struct PackageDemand: Identifiable, Codable, Sendable {
    public let name: String
    public let bytes: Int64?
    public let cached: Bool
    public let requests: Int
    public var id: String { name }

    public init(name: String, bytes: Int64?, cached: Bool, requests: Int) {
        self.name = name
        self.bytes = bytes
        self.cached = cached
        self.requests = requests
    }
}

public struct CachePressure: Codable, Sendable {
    public let percent: Int

    public init(percent: Int) { self.percent = percent }

    public init(rejectedForSpace: Bool = false, evictionAge: TimeInterval? = nil, evicted: Bool = false) {
        if rejectedForSpace { percent = 100 }
        else if let age = evictionAge {
            switch age / 86_400 {
            case ..<1: percent = 80
            case ..<7: percent = 60
            case ..<30: percent = 40
            default: percent = 20
            }
        } else { percent = evicted ? 20 : 0 }
    }

    public var explanation: String {
        switch percent {
        case 100: "Eine Anfrage wurde wegen Platzmangel abgelehnt."
        case 80: "Der Cache hat Inhalte verdrängt, die jünger als ein Tag waren."
        case 60: "Der Cache hat Inhalte verdrängt, die jünger als sieben Tage waren."
        case 40: "Der Cache hat Inhalte verdrängt, die jünger als 30 Tage waren."
        case 20: "Der Cache hat weitere Inhalte verdrängt."
        default: "Keine Verdrängung und keine Ablehnung wegen Platzmangel."
        }
    }
}

public enum LinkDirection: String, CaseIterable, Codable, Sendable { case rx = "Empfang", tx = "Versand" }

public struct LinkInterface: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let megabitsPerSecond: Double?
    public var name: String { label == id ? id : "\(label) (\(id))" }

    public init(id: String, label: String, megabitsPerSecond: Double?) {
        self.id = id
        self.label = label
        self.megabitsPerSecond = megabitsPerSecond
    }
}

public struct LinkSample: Identifiable, Codable, Equatable, Sendable {
    public let time: Date
    public let receive: Double
    public let send: Double
    public let utilization: Double?
    public var id: Date { time }

    public init(time: Date, receive: Double, send: Double, utilization: Double? = nil) {
        self.time = time
        self.receive = receive
        self.send = send
        self.utilization = utilization
    }
}

public struct LinkIncident: Identifiable, Codable, Sendable {
    public let id: String
    public let interface: String
    public let started: Date
    public var ended: Date
    public let direction: LinkDirection
    public var peak: Double
    public let capacity: Double
    public var duration: TimeInterval { ended.timeIntervalSince(started) }

    public init(interface: String, started: Date, ended: Date, direction: LinkDirection, peak: Double, capacity: Double) {
        id = UUID().uuidString.lowercased()
        self.interface = interface
        self.started = started
        self.ended = ended
        self.direction = direction
        self.peak = peak
        self.capacity = capacity
    }
}

public struct ServiceReading: Codable, Sendable {
    public let time: Date
    public let fill: FillMetrics?
    public let availableBytes: Int64?
    public let minimumFreeBytes: Int64

    public init(time: Date, fill: FillMetrics?, availableBytes: Int64?, minimumFreeBytes: Int64) {
        self.time = time
        self.fill = fill
        self.availableBytes = availableBytes
        self.minimumFreeBytes = minimumFreeBytes
    }
}

public struct ServedData: Codable, Sendable {
    public let total: Int64
    public let cache: Int64
    public let shared: Int64?
    public let jcds: Int64
    public let downloadedFromJCDS: Int64

    public init(total: Int64, cache: Int64, shared: Int64, jcds: Int64, downloadedFromJCDS: Int64) {
        self.total = total
        self.cache = cache
        self.shared = shared
        self.jcds = jcds
        self.downloadedFromJCDS = downloadedFromJCDS
    }
}

public struct DownloadActivityInterval: Identifiable, Codable, Equatable, Sendable {
    public let start: Date
    public let clients: Int?
    public let jcds: Int?
    public var id: Date { start }

    public init(start: Date, clients: Int?, jcds: Int?) {
        self.start = start
        self.clients = clients
        self.jcds = jcds
    }
}

public struct DownloadActivityHistory: Codable, Equatable, Sendable {
    public let intervalMinutes: Int
    public let points: [DownloadActivityInterval]
    private let resolutionSeconds: Int?
    public var intervalSeconds: Int { resolutionSeconds ?? intervalMinutes * 60 }

    public init(intervalMinutes: Int, points: [DownloadActivityInterval], resolutionSeconds: Int? = nil) {
        self.intervalMinutes = intervalMinutes
        self.points = points
        self.resolutionSeconds = resolutionSeconds
    }
}

public struct LiveChartSnapshot: Codable, Equatable, Sendable {
    public let interval: DateInterval
    public let demand: [DemandInterval]
    public let downloadActivity: DownloadActivityHistory

    public init(interval: DateInterval, demand: [DemandInterval], downloadActivity: DownloadActivityHistory) {
        self.interval = interval
        self.demand = demand
        self.downloadActivity = downloadActivity
    }
}

public struct ObservationSnapshot: Codable, Sendable {
    public let interval: DateInterval
    public let demand: [DemandInterval]
    public let intervalMinutes: Int
    public let subnets: [SubnetDemand]
    public let packages: [PackageDemand]
    public let pressure: CachePressure
    public let cachedPackages: Int
    public let cachedPackageBytes: Int64?
    public let links: [LinkInterface]
    public let linkSamples: [String: [LinkSample]]
    public let incidents: [LinkIncident]
    public let serviceReadings: [ServiceReading]
    public let servedData: ServedData?
    public let downloadActivity: DownloadActivityHistory?

    public var requests: Int { demand.reduce(0) { $0 + $1.requests } }
    public var localHits: Int { demand.reduce(0) { $0 + $1.cacheHits } }
    public var downloads: Int { demand.reduce(0) { $0 + $1.downloads } }
    public var sharedRequests: Int { demand.reduce(0) { $0 + $1.sharedRequests } }

    public init(interval: DateInterval, demand: [DemandInterval], intervalMinutes: Int, subnets: [SubnetDemand],
                packages: [PackageDemand], pressure: CachePressure, cachedPackages: Int, links: [LinkInterface],
                linkSamples: [String: [LinkSample]], incidents: [LinkIncident], serviceReadings: [ServiceReading],
                servedData: ServedData? = nil, cachedPackageBytes: Int64? = nil,
                downloadActivity: DownloadActivityHistory? = nil) {
        self.interval = interval
        self.demand = demand
        self.intervalMinutes = intervalMinutes
        self.subnets = subnets
        self.packages = packages
        self.pressure = pressure
        self.cachedPackages = cachedPackages
        self.cachedPackageBytes = cachedPackageBytes
        self.links = links
        self.linkSamples = linkSamples
        self.incidents = incidents
        self.serviceReadings = serviceReadings
        self.servedData = servedData
        self.downloadActivity = downloadActivity
    }
}

public struct ObservationQuery: Codable, Sendable {
    public enum ServiceDetails: String, Codable, Sendable {
        case summary, upstreamHistory
    }

    public struct Cursor: Codable, Sendable {
        public let time: Date
        public let id: String

        public init(_ event: ObservedEvent) { time = event.time; id = event.id }
    }

    public let hours: Int?
    public let eventsOnly: Bool
    public let level: EventLevel?
    public let kind: EventKind?
    public let search: String
    public let cursor: Cursor?
    public let afterEventSequence: Int64?
    public let liveChartOffsetSeconds: Int?
    public let serviceDetails: ServiceDetails?

    public init(hours: Int?, eventsOnly: Bool = false, level: EventLevel? = nil, kind: EventKind? = nil,
                search: String = "", cursor: Cursor? = nil, afterEventSequence: Int64? = nil,
                liveChartOffsetSeconds: Int? = nil, serviceDetails: ServiceDetails? = nil) {
        self.hours = hours
        self.eventsOnly = eventsOnly
        self.level = level
        self.kind = kind
        self.search = search
        self.cursor = cursor
        self.afterEventSequence = afterEventSequence
        self.liveChartOffsetSeconds = liveChartOffsetSeconds
        self.serviceDetails = serviceDetails
    }
}

public struct ObservationReply: Codable, Sendable {
    public let snapshot: ObservationSnapshot?
    public let events: [ObservedEvent]
    public let hasMore: Bool
    public let debugEnabled: Bool
    public let eventSequence: Int64?
    public let eventWindowStart: Date?
    public let liveCharts: LiveChartSnapshot?
    public let serviceDiagnostics: ServiceDiagnostics?

    public init(snapshot: ObservationSnapshot? = nil, events: [ObservedEvent] = [], hasMore: Bool = false, debugEnabled: Bool,
                eventSequence: Int64? = nil, eventWindowStart: Date? = nil, liveCharts: LiveChartSnapshot? = nil,
                serviceDiagnostics: ServiceDiagnostics? = nil) {
        self.snapshot = snapshot
        self.events = events
        self.hasMore = hasMore
        self.debugEnabled = debugEnabled
        self.eventSequence = eventSequence
        self.eventWindowStart = eventWindowStart
        self.liveCharts = liveCharts
        self.serviceDiagnostics = serviceDiagnostics
    }
}

public struct ServiceDiagnostics: Codable, Sendable {
    public struct Transfer: Codable, Sendable {
        public let time: Date
        public let verified: Bool
        public let httpStatus: Int?
        public let failure: UpstreamTransferFailure?

        public init(time: Date, verified: Bool, httpStatus: Int?, failure: UpstreamTransferFailure?) {
            self.time = time
            self.verified = verified
            self.httpStatus = httpStatus
            self.failure = failure
        }
    }

    public struct Interval: Codable, Identifiable, Sendable {
        public let start: Date
        public let verified: Int
        public let failed: Int
        public let bytes: Int64
        public var id: Date { start }

        public init(start: Date, verified: Int, failed: Int, bytes: Int64) {
            self.start = start
            self.verified = verified
            self.failed = failed
            self.bytes = bytes
        }
    }

    public struct History: Codable, Sendable {
        public let interval: DateInterval
        public let intervalMinutes: Int
        public let samples: [Interval]
        public var verified: Int { samples.reduce(0) { $0 + $1.verified } }
        public var failed: Int { samples.reduce(0) { $0 + $1.failed } }
        public var bytes: Int64 { samples.reduce(0) { $0 + $1.bytes } }

        public init(interval: DateInterval, intervalMinutes: Int, samples: [Interval]) {
            self.interval = interval
            self.intervalMinutes = intervalMinutes
            self.samples = samples
        }
    }

    public let cachedPackages: Int?
    public let cachedBytes: Int64?
    public let recentStorageRejection: Date?
    public let lastTransfer: Transfer?
    public let upstreamHistory: History?

    public init(cachedPackages: Int?, cachedBytes: Int64?, recentStorageRejection: Date?,
                lastTransfer: Transfer?, upstreamHistory: History?) {
        self.cachedPackages = cachedPackages
        self.cachedBytes = cachedBytes
        self.recentStorageRejection = recentStorageRejection
        self.lastTransfer = lastTransfer
        self.upstreamHistory = upstreamHistory
    }
}
