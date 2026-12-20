import Foundation
import Security

public enum Service: String, Codable, CaseIterable, Identifiable, Sendable {
    case gateway, helper

    public var id: Self { self }

    public var executable: String {
        switch self {
        case .gateway: "JCDSCacheGateway"
        case .helper: "JCDSCacheHelper"
        }
    }

    public var signingIdentifier: String { "ch.appfruit.jcds-cache.platform.\(rawValue)" }

    public func machName(sessionProof: Bool) -> String {
        sessionProof ? "\(signingIdentifier).session" : signingIdentifier
    }
}

public enum Prototype {
    public static let appIdentifier = "ch.appfruit.JCDSCacher"
    public static let preferencesDomain = "ch.appfruit.JCDSAssetCache.PlatformPrototype"
    public static let managedKey = "PlatformProbeValue"
    public static let fixtureAccount = "Phase0Fixture"
}

public enum GatewayAvailability: String, Codable, Sendable {
    case draining, paused, expired
}

public struct JamfPackageActivity: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable { case catalog, packageURL }
    public enum Result: String, Codable, Sendable {
        case succeeded, notFound, accessDenied, timedOut, unavailable, invalidResponse, rejectedDestination
    }
    public enum Authentication: String, Codable, Sendable { case reusedToken, requestedToken }

    public let observedAt: Date
    public let operation: Operation
    public let result: Result
    public let authentication: Authentication?

    public init(observedAt: Date, operation: Operation, result: Result, authentication: Authentication?) {
        self.observedAt = observedAt
        self.operation = operation
        self.result = result
        self.authentication = authentication
    }
}

public struct Status: Codable, Sendable {
    public let service: Service
    public let uid: UInt32
    public let helperReachable: Bool?
    public let fixtureReadable: Bool?
    public let managedValue: String?
    public let managedValueIsForced: Bool
    public let cache: CacheOperationalStatus?
    public let fillLimit: FillLimit?
    public let settings: CacheSettingsSnapshot?
    public let tlsIdentity: TLSIdentityStatus?
    public let cacheFolderIssue: CacheFolderIssue?
    public let gatewayAvailability: GatewayAvailability?
    public let jamfPackageActivity: JamfPackageActivity?
    public let downloadAuthentication: DownloadAuthenticationStatus?

    public init(
        service: Service, uid: UInt32, helperReachable: Bool?, fixtureReadable: Bool?,
        managedValue: String?, managedValueIsForced: Bool, cache: CacheOperationalStatus? = nil,
        fillLimit: FillLimit? = nil, settings: CacheSettingsSnapshot? = nil, tlsIdentity: TLSIdentityStatus? = nil,
        cacheFolderIssue: CacheFolderIssue? = nil, gatewayAvailability: GatewayAvailability? = nil,
        jamfPackageActivity: JamfPackageActivity? = nil, downloadAuthentication: DownloadAuthenticationStatus? = nil
    ) {
        self.service = service
        self.uid = uid
        self.helperReachable = helperReachable
        self.fixtureReadable = fixtureReadable
        self.managedValue = managedValue
        self.managedValueIsForced = managedValueIsForced
        self.cache = cache
        self.fillLimit = fillLimit
        self.settings = settings
        self.tlsIdentity = tlsIdentity
        self.cacheFolderIssue = cacheFolderIssue
        self.gatewayAvailability = gatewayAvailability
        self.jamfPackageActivity = jamfPackageActivity
        self.downloadAuthentication = downloadAuthentication
    }
}

public struct FillMetrics: Codable, Sendable {
    public let active: Int
    public let queued: Int
    public let queuePeak: Int
    public let queueTimeouts: Int
    public let queueRejections: Int
    public let queueAdmissions: Int
    public let queueWaitMilliseconds: Double
    public let storageRejections: Int
    public let completed: Int
    public let failed: Int
    public let maxConcurrentFills: Int?
    public let sessionID: UUID?
    public let activeDownloads: Int?
    public let cleanup: CleanupMetrics?

    public init(active: Int, queued: Int, queuePeak: Int, queueTimeouts: Int, queueRejections: Int,
                queueAdmissions: Int, queueWaitMilliseconds: Double, storageRejections: Int, completed: Int, failed: Int,
                maxConcurrentFills: Int? = nil, sessionID: UUID? = nil, cleanup: CleanupMetrics? = nil,
                activeDownloads: Int? = nil) {
        self.active = active
        self.queued = queued
        self.queuePeak = queuePeak
        self.queueTimeouts = queueTimeouts
        self.queueRejections = queueRejections
        self.queueAdmissions = queueAdmissions
        self.queueWaitMilliseconds = queueWaitMilliseconds
        self.storageRejections = storageRejections
        self.completed = completed
        self.failed = failed
        self.maxConcurrentFills = maxConcurrentFills
        self.sessionID = sessionID
        self.activeDownloads = activeDownloads
        self.cleanup = cleanup
    }
}

public struct CacheOperationalStatus: Codable, Sendable {
    public let ready: Bool
    public let tls: Bool
    public let availableBytes: Int64?
    public let minimumFreeBytes: Int64
    public let helper: FillMetrics?
    public let traffic: GatewayTrafficStatus?

    public init(tls: Bool, availableBytes: Int64?, minimumFreeBytes: Int64, helper: FillMetrics?,
                traffic: GatewayTrafficStatus? = nil) {
        ready = availableBytes.map { $0 >= minimumFreeBytes } == true && helper != nil
        self.tls = tls
        self.availableBytes = availableBytes
        self.minimumFreeBytes = minimumFreeBytes
        self.helper = helper
        self.traffic = traffic
    }
}

@objc public protocol StatusProtocol {
    func testJamfAuthentication(reply: @escaping @Sendable (Data?) -> Void)
    func inspectJamfDistributionPoints(reply: @escaping @Sendable (Data?) -> Void)
    func readStatus(reply: @escaping (Data?) -> Void)
    func gatewayCSR(_ regenerate: Bool, authorization: Data, reply: @escaping @Sendable (Data?) -> Void)
    func readObservations(_ query: Data, reply: @escaping (Data?) -> Void)
    func setFillLimit(_ value: Int, authorization: Data, reply: @escaping @Sendable (String?) -> Void)
    func setCacheSettings(_ change: Data, authorization: Data, reply: @escaping @Sendable (String?) -> Void)
    func readCachedPackage(_ name: String, reply: @escaping @Sendable (Data?) -> Void)
    func removeCachedPackage(_ identity: Data, authorization: Data, reply: @escaping @Sendable (String?) -> Void)
    func repairCacheFolder(authorization: Data, reply: @escaping @Sendable (String?) -> Void)
    func changeDownloadAuthentication(_ action: String, authorization: Data, reply: @escaping @Sendable (Data?) -> Void)
    func setJamfSecret(_ secret: Data, account: String, authorization: Data, reply: @escaping @Sendable (String?) -> Void)
}

public enum PlatformError: Error, LocalizedError, Sendable {
    case invalidSigningRequirement
    case invalidResponse
    case timeout

    public var errorDescription: String? {
        switch self {
        case .invalidSigningRequirement: "The code-signing identity is missing or invalid."
        case .invalidResponse: "The service returned an invalid status."
        case .timeout: "The service did not respond in time."
        }
    }
}

public enum PeerRequirement {
    public static func developer(team: String, identifier: String) throws -> String {
        let teamCharacters = Array(team.utf8)
        guard teamCharacters.count == 10, teamCharacters.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0)
        }), !identifier.isEmpty, identifier.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46
        }) else { throw PlatformError.invalidSigningRequirement }
        return try validate("anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(identifier)\"")
    }

    #if DEBUG
    public static func sessionProof(cdhash: String) throws -> String {
        let bytes = Array(cdhash.utf8)
        guard bytes.count == 40, bytes.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { throw PlatformError.invalidSigningRequirement }
        return try validate("cdhash H\"\(cdhash)\"")
    }
    #endif

    private static func validate(_ expression: String) throws -> String {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess else {
            throw PlatformError.invalidSigningRequirement
        }
        return expression
    }
}

public enum StatusClient {
    public static func read(_ service: Service, team: String) async throws -> Status {
        let requirement = try PeerRequirement.developer(team: team, identifier: service.signingIdentifier)
        return try await read(service, sessionProof: false, requirement: requirement)
    }

    #if DEBUG
    public static func readSessionProof(_ service: Service, expectedCDHash: String) async throws -> Status {
        let requirement = try PeerRequirement.sessionProof(cdhash: expectedCDHash)
        return try await read(service, sessionProof: true, requirement: requirement)
    }
    #endif

    public static func testJamfAuthentication(team: String) async throws -> JamfAuthenticationResult {
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.helper.signingIdentifier)
        let data = try await exchange(.helper, sessionProof: false, requirement: requirement, timeout: .seconds(18)) { peer, reply in
            // Relay the @Sendable callback through the stream continuation.
            peer.testJamfAuthentication(reply: reply)
        }
        return try JSONDecoder().decode(JamfAuthenticationResult.self, from: data)
    }

    public static func inspectJamfDistributionPoints(team: String) async throws -> JamfDistributionPointReport {
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.helper.signingIdentifier)
        let data = try await exchange(.helper, sessionProof: false, requirement: requirement, timeout: .seconds(55)) {
            $0.inspectJamfDistributionPoints(reply: $1)
        }
        return try JSONDecoder().decode(JamfDistributionPointReport.self, from: data)
    }

    public static func readCachedPackage(_ name: String, team: String) async throws -> CachedPackageDetails? {
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.helper.signingIdentifier)
        let data = try await exchange(.helper, sessionProof: false, requirement: requirement) { peer, reply in
            peer.readCachedPackage(name, reply: reply)
        }
        return try JSONDecoder().decode(CachedPackageDetails?.self, from: data)
    }

    public static func readObservations(_ query: ObservationQuery, team: String) async throws -> ObservationReply {
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.gateway.signingIdentifier)
        let encoded = try JSONEncoder().encode(query)
        let data = try await exchange(.gateway, sessionProof: false, requirement: requirement) { peer, reply in
            peer.readObservations(encoded, reply: reply)
        }
        return try JSONDecoder().decode(ObservationReply.self, from: data)
    }

    private static func read(_ service: Service, sessionProof: Bool, requirement: String) async throws -> Status {
        let data = try await exchange(service, sessionProof: sessionProof, requirement: requirement) { $0.readStatus(reply: $1) }
        let status = try JSONDecoder().decode(Status.self, from: data)
        guard status.service == service, status.uid == (sessionProof ? geteuid() : 0) else { throw PlatformError.invalidResponse }
        return status
    }

    static func exchange(
        _ service: Service, sessionProof: Bool, requirement: String, timeout: Duration = .seconds(5),
        invoke: @escaping @Sendable (StatusProtocol, @escaping @Sendable (Data?) -> Void) -> Void
    ) async throws -> Data {
        let connection = NSXPCConnection(
            machServiceName: service.machName(sessionProof: sessionProof),
            options: sessionProof ? [] : .privileged
        )
        connection.remoteObjectInterface = NSXPCInterface(with: StatusProtocol.self)
        return try await exchange(connection, requirement: requirement, timeout: timeout, invoke: invoke)
    }

    static func exchange<Peer>(
        _ connection: NSXPCConnection, requirement: String, timeout: Duration = .seconds(5),
        invoke: @escaping @Sendable (Peer, @escaping @Sendable (Data?) -> Void) -> Void
    ) async throws -> Data {
        connection.setCodeSigningRequirement(requirement)
        connection.resume()
        defer { connection.invalidate() }

        let replies = AsyncThrowingStream<Data, Error> { continuation in
            guard let peer = connection.remoteObjectProxyWithErrorHandler({
                continuation.finish(throwing: $0)
            }) as? Peer else {
                continuation.finish(throwing: PlatformError.invalidResponse)
                return
            }
            invoke(peer) { data in
                if let data {
                    continuation.yield(data)
                    continuation.finish()
                } else {
                    continuation.finish(throwing: PlatformError.invalidResponse)
                }
            }
        }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                var iterator = replies.makeAsyncIterator()
                guard let data = try await iterator.next() else { throw PlatformError.invalidResponse }
                return data
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw PlatformError.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw PlatformError.invalidResponse }
            return result
        }
    }
}
