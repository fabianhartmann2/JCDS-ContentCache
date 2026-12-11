import Foundation

public struct CachedPackageIdentity: Codable, Equatable, Sendable {
    public let name: String
    public let instance: String

    public init(name: String, instance: String) {
        self.name = name
        self.instance = instance
    }

    public static let maximumEncodedBytes = 4_096
}

public struct CachedPackageDetails: Codable, Sendable {
    public let identity: CachedPackageIdentity
    public let sizeBytes: Int64
    public let sha3: String
    public let publishedAt: Date?
    public let lastAccessAt: Date

    public init(identity: CachedPackageIdentity, sizeBytes: Int64, sha3: String, publishedAt: Date?, lastAccessAt: Date) {
        self.identity = identity
        self.sizeBytes = sizeBytes
        self.sha3 = sha3
        self.publishedAt = publishedAt
        self.lastAccessAt = lastAccessAt
    }
}

public enum CachedPackageError: String, Error, LocalizedError, Sendable {
    case invalidPackage, unavailable, unauthorized, cancelled, busy, changed, applying, storage

    public var errorDescription: String? {
        switch self {
        case .invalidPackage: "Der Paketname ist ungültig."
        case .unavailable: "Der Cache-Dienst ist nicht erreichbar."
        case .unauthorized: "Zum Entfernen ist eine Administratorfreigabe nötig."
        case .cancelled: "Die Administratorfreigabe wurde abgebrochen."
        case .busy: "Das Paket wird gerade ausgeliefert. Versuche es nach dem Download erneut."
        case .changed: "Die lokale Kopie hat sich geändert. Prüfe die aktuellen Paketdetails."
        case .applying: "Der Cache übernimmt gerade Einstellungen. Versuche es danach erneut."
        case .storage: "Auf die lokale Paketkopie konnte nicht zugegriffen werden."
        }
    }
}

public enum CachedPackageClient {
    public static func requestRemoval(_ identity: CachedPackageIdentity, team: String) async throws {
        let data = try JSONEncoder().encode(identity)
        guard data.count <= CachedPackageIdentity.maximumEncodedBytes else { throw CachedPackageError.invalidPackage }
        let connection = NSXPCConnection(serviceName: FillLimit.brokerIdentifier)
        let requirement = try PeerRequirement.developer(team: team, identifier: FillLimit.brokerIdentifier)
        try await FillLimitClient.send(connection, interface: NSXPCInterface(with: FillLimitAuthorizationProtocol.self),
                                       requirement: requirement, timeout: .seconds(120), decodeError: decodeError) { proxy, reply in
            guard let broker = proxy as? FillLimitAuthorizationProtocol else { return false }
            broker.authorizeCachedPackageRemoval(data, reply: reply)
            return true
        }
    }

    public static func authorizedRemoval(_ payload: Data, authorization: Data, team: String) async throws {
        let connection = NSXPCConnection(machServiceName: Service.helper.machName(sessionProof: false), options: .privileged)
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.helper.signingIdentifier)
        try await FillLimitClient.send(connection, interface: NSXPCInterface(with: StatusProtocol.self),
                                       requirement: requirement, timeout: .seconds(5), decodeError: decodeError) { proxy, reply in
            guard let helper = proxy as? StatusProtocol else { return false }
            helper.removeCachedPackage(payload, authorization: authorization, reply: reply)
            return true
        }
    }

    private static func decodeError(_ code: String) -> any Error {
        CachedPackageError(rawValue: code) ?? .unavailable
    }
}
