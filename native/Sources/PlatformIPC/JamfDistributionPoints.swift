import Foundation

public struct JamfDistributionPointReport: Codable, Equatable, Sendable {
    public enum Problem: String, Codable, Equatable, Error, Sendable {
        case configuration, credentials, distributionPointPrivilege, networkSegmentPrivilege
        case unsupported, timeout, unavailable, invalidResponse
    }

    public let checkedAt: Date?
    public let cachePort: Int?
    public let points: [JamfDistributionPoint]
    public let problem: Problem?
    public let segmentProblem: Problem?

    public init(checkedAt: Date, cachePort: Int, points: [JamfDistributionPoint], segmentProblem: Problem? = nil) {
        self.checkedAt = checkedAt
        self.cachePort = cachePort
        self.points = points
        self.problem = nil
        self.segmentProblem = segmentProblem
    }

    public init(problem: Problem) {
        checkedAt = nil
        cachePort = nil
        points = []
        self.problem = problem
        segmentProblem = nil
    }
}

public struct JamfDistributionPoint: Codable, Equatable, Identifiable, Sendable {
    public enum Match: String, Codable, Equatable, Sendable {
        case hostname, dnsSAN, pendingName
    }

    public enum Failover: Codable, Equatable, Sendable {
        case cloud, distributionPoint(String), none, unknown
    }

    public let id: String
    public let name: String
    public let host: String
    public let match: Match
    public let httpsEnabled: Bool
    public let httpsPort: Int?
    public let httpsContext: String?
    public let httpsAuthentication: String?
    public let failover: Failover
    /// An absent value means the read or association could not be verified.
    public let segments: [JamfNetworkSegment]?

    public init(id: String, name: String, host: String, match: Match, httpsEnabled: Bool,
                httpsPort: Int?, httpsContext: String?, httpsAuthentication: String?,
                failover: Failover, segments: [JamfNetworkSegment]?) {
        self.id = id
        self.name = name
        self.host = host
        self.match = match
        self.httpsEnabled = httpsEnabled
        self.httpsPort = httpsPort
        self.httpsContext = httpsContext
        self.httpsAuthentication = httpsAuthentication
        self.failover = failover
        self.segments = segments
    }

    public func hasPortMismatch(cachePort: Int) -> Bool {
        httpsEnabled && httpsPort.map { $0 != cachePort } == true
    }
}

public struct JamfNetworkSegment: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let name: String
    public let firstAddress: String
    public let lastAddress: String

    public init(id: Int, name: String, firstAddress: String, lastAddress: String) {
        self.id = id
        self.name = name
        self.firstAddress = firstAddress
        self.lastAddress = lastAddress
    }
}
