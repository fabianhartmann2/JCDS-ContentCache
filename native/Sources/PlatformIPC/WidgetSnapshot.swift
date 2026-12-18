import Foundation

public enum WidgetMetrics {
    public static let chartKind = "cache.chart"
    public static let bundleIdentifier = "ch.appfruit.JCDSCacher.Widgets"
    public static let serviceName = "ch.appfruit.jcds-cache.platform.gateway.widgets"
}

public struct WidgetSnapshot: Codable, Sendable {
    public let interval: DateInterval
    public let demandIntervalMinutes: Int
    public let demand: [DemandInterval]
    public let downloadActivity: DownloadActivityHistory
    public let subnets: [SubnetDemand]
    public let link: LinkInterface?
    public let linkSamples: [LinkSample]
    public let dataServed: Int64?
    public let cachedPackages: Int?
    public let cachedBytes: Int64?
    public let pressure: Int?
    public let activeClients: Int?
    public let activeJCDS: Int?

    public var requests: Int { demand.reduce(0) { $0 + $1.requests } }
    public var cacheHits: Int { demand.reduce(0) { $0 + $1.cacheHits } }
    public var jcdsDownloads: Int { demand.reduce(0) { $0 + $1.downloads } }

    public init(interval: DateInterval, demandIntervalMinutes: Int, demand: [DemandInterval],
                downloadActivity: DownloadActivityHistory, subnets: [SubnetDemand], link: LinkInterface?,
                linkSamples: [LinkSample], dataServed: Int64?, cachedPackages: Int?, cachedBytes: Int64?,
                pressure: Int?, activeClients: Int?, activeJCDS: Int?) {
        self.interval = interval
        self.demandIntervalMinutes = demandIntervalMinutes
        self.demand = demand
        self.downloadActivity = downloadActivity
        self.subnets = subnets
        self.link = link
        self.linkSamples = linkSamples
        self.dataServed = dataServed
        self.cachedPackages = cachedPackages
        self.cachedBytes = cachedBytes
        self.pressure = pressure
        self.activeClients = activeClients
        self.activeJCDS = activeJCDS
    }
}

@objc public protocol WidgetSnapshotProtocol {
    func readWidgetSnapshot(hours: Int, reply: @escaping @Sendable (Data?) -> Void)
}

public enum WidgetSnapshotClient {
    public static func read(hours: Int, team: String) async throws -> WidgetSnapshot {
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.gateway.signingIdentifier)
        let connection = NSXPCConnection(machServiceName: WidgetMetrics.serviceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: WidgetSnapshotProtocol.self)
        let data = try await StatusClient.exchange(connection, requirement: requirement) { (peer: WidgetSnapshotProtocol, reply) in
            peer.readWidgetSnapshot(hours: hours, reply: reply)
        }
        return try JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }
}
