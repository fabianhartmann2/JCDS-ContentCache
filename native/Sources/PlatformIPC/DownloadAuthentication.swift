import Foundation

public struct DownloadAuthenticationPolicy: Codable, Equatable, Sendable {
    public static let requirementKey = "requireDownloadCredentials"
    public let localRequired: Bool
    public let isManaged: Bool
    public let managedRequired: Bool?

    public init(localRequired: Bool, isManaged: Bool, managedRequired: Bool?) {
        self.localRequired = localRequired
        self.isManaged = isManaged
        self.managedRequired = managedRequired
    }

    public var invalidProfile: Bool { isManaged && managedRequired == nil }
    public var required: Bool { isManaged ? (managedRequired ?? true) : localRequired }
}

public struct DownloadAuthenticationStatus: Codable, Equatable, Sendable {
    public enum CredentialState: String, Codable, Sendable { case notGenerated, available, missing, unavailable }

    public struct RotationCompletion: Codable, Equatable, Sendable {
        public enum Outcome: String, Codable, Sendable { case revoked, expired, replacedImmediately }

        public let outcome: Outcome
        public let endedAt: Date
        public let verifiedAt: Date?

        public init(outcome: Outcome, endedAt: Date, verifiedAt: Date?) {
            self.outcome = outcome
            self.endedAt = endedAt
            self.verifiedAt = verifiedAt
        }
    }

    public let policy: DownloadAuthenticationPolicy
    public let credentials: CredentialState
    public let replacementPrepared: Bool
    public let overlapEnds: Date?
    public let replacementVerifiedAt: Date?
    public let lastRotation: RotationCompletion?

    public init(policy: DownloadAuthenticationPolicy, credentials: CredentialState,
                replacementPrepared: Bool, overlapEnds: Date?, replacementVerifiedAt: Date? = nil,
                lastRotation: RotationCompletion? = nil) {
        self.policy = policy
        self.credentials = credentials
        self.replacementPrepared = replacementPrepared
        self.overlapEnds = overlapEnds
        self.replacementVerifiedAt = replacementVerifiedAt
        self.lastRotation = lastRotation
    }

    public var blocksPackages: Bool { policy.invalidProfile || (policy.required && credentials != .available) }
}

public struct DownloadCredential: Codable, Equatable, Sendable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public enum DownloadAuthenticationAction: String, Sendable {
    case generate, require, disable, reveal, revealReplacement
    case prepareRotation, discardReplacement, beginRotation, replaceImmediately, finishRotation
}

public struct DownloadAuthenticationReply: Codable, Sendable {
    public enum Problem: String, Error, Codable, LocalizedError, Sendable {
        case unavailable, unauthorized, cancelled, managed, invalidState, keychain, verificationRequired

        public var errorDescription: String? {
            switch self {
            case .unavailable: "Gateway nicht erreichbar."
            case .unauthorized: "Administratorrechte sind erforderlich."
            case .cancelled: "Autorisierung abgebrochen."
            case .managed: "Die Download-Anmeldung wird durch MDM gesteuert."
            case .invalidState: "Die Aktion ist im aktuellen Zustand nicht möglich."
            case .verificationRequired: "Ein vollständiger Paketabruf mit den neuen Zugangsdaten fehlt noch."
            case .keychain: "Download-Zugangsdaten konnten im Systemschlüsselbund nicht gelesen oder gespeichert werden."
            }
        }
    }

    public let status: DownloadAuthenticationStatus?
    public let credential: DownloadCredential?
    public let problem: Problem?

    public init(status: DownloadAuthenticationStatus? = nil, credential: DownloadCredential? = nil, problem: Problem? = nil) {
        self.status = status
        self.credential = credential
        self.problem = problem
    }
}

public enum DownloadAuthenticationClient {
    public static func perform(_ action: DownloadAuthenticationAction, team: String) async throws -> DownloadAuthenticationReply {
        let connection = NSXPCConnection(serviceName: FillLimit.brokerIdentifier)
        connection.remoteObjectInterface = NSXPCInterface(with: FillLimitAuthorizationProtocol.self)
        let requirement = try PeerRequirement.developer(team: team, identifier: FillLimit.brokerIdentifier)
        let data = try await StatusClient.exchange(connection, requirement: requirement, timeout: .seconds(120)) {
            (broker: FillLimitAuthorizationProtocol, reply) in
            broker.authorizeDownloadAuthentication(action.rawValue, reply: reply)
        }
        let response = try JSONDecoder().decode(DownloadAuthenticationReply.self, from: data)
        if let problem = response.problem { throw problem }
        return response
    }

    public static func authorized(_ action: DownloadAuthenticationAction, authorization: Data, team: String) async throws -> Data {
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.gateway.signingIdentifier)
        return try await StatusClient.exchange(.gateway, sessionProof: false, requirement: requirement) {
            $0.changeDownloadAuthentication(action.rawValue, authorization: authorization, reply: $1)
        }
    }
}
