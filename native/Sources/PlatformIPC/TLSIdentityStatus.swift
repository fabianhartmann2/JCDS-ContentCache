import Foundation

public struct TLSIdentityStatus: Codable, Sendable {
    public enum Change: String, Codable, Sendable {
        case awaitingCertificate, invalidCertificate, invalidNames, requestUnavailable
    }
    public struct Certificate: Codable, Sendable {
        public enum Source: String, Codable, Sendable {
            case bootstrap, local, managed, retained
        }

        public let source: Source
        public let fingerprint: String
        public let validUntil: Date
        public let dnsNames: [String]
        public let ipAddresses: [String]
        public let subject: String?

        public init(source: Source, fingerprint: String, validUntil: Date, dnsNames: [String], ipAddresses: [String],
                    subject: String? = nil) {
            self.subject = subject
            self.source = source
            self.fingerprint = fingerprint
            self.validUntil = validUntil
            self.dnsNames = dnsNames
            self.ipAddresses = ipAddresses
        }
    }

    public struct Request: Codable, Sendable {
        public let path: String
        public let pem: Data
        public let createdAt: Date
        public let publicKeyFingerprint: String
        public let dnsNames: [String]
        public let ipAddresses: [String]
        public let commonName: String?

        public init(path: String, pem: Data, createdAt: Date, publicKeyFingerprint: String, dnsNames: [String],
                    ipAddresses: [String], commonName: String? = nil) {
            self.commonName = commonName
            self.path = path
            self.pem = pem
            self.createdAt = createdAt
            self.publicKeyFingerprint = publicKeyFingerprint
            self.dnsNames = dnsNames
            self.ipAddresses = ipAddresses
        }
    }

    public let certificate: Certificate?
    public let request: Request?
    public let isServing: Bool
    public let activeHostname: String?
    public let desiredHostname: String?
    public let change: Change?
    public let missingDNSNames: [String]?

    public init(certificate: Certificate?, request: Request?, isServing: Bool,
                activeHostname: String? = nil, desiredHostname: String? = nil, change: Change? = nil,
                missingDNSNames: [String]? = nil) {
        self.certificate = certificate
        self.request = request
        self.isServing = isServing
        self.activeHostname = activeHostname
        self.desiredHostname = desiredHostname
        self.change = change
        self.missingDNSNames = missingDNSNames
    }
}


public struct CSRReply: Codable, Sendable {
    public let request: TLSIdentityStatus.Request?
    public let error: CacheSettingsError?

    public init(request: TLSIdentityStatus.Request? = nil, error: CacheSettingsError? = nil) {
        self.request = request
        self.error = error
    }
}


public enum CSRClient {
    public static let cliIdentifier = "ch.appfruit.JCDSAssetCache.CLI"

    public static func requestRegeneration(team: String) async throws {
        let requirement = try PeerRequirement.developer(team: team, identifier: FillLimit.brokerIdentifier)
        let connection = NSXPCConnection(serviceName: FillLimit.brokerIdentifier)
        do {
            try await FillLimitClient.send(connection, interface: NSXPCInterface(with: FillLimitAuthorizationProtocol.self),
                                           requirement: requirement, timeout: .seconds(120),
                                           decodeError: { CacheSettingsError(rawValue: $0) ?? .csr }) { proxy, reply in
                guard let broker = proxy as? FillLimitAuthorizationProtocol else { return false }
                broker.authorizeCSRRegeneration(reply: reply)
                return true
            }
        } catch let error as FillLimitError {
            throw CacheSettingsError(rawValue: error.rawValue) ?? CacheSettingsError.csr
        }
    }

    public static func request(team: String, regenerate: Bool = false, authorization: Data = Data()) async throws
        -> TLSIdentityStatus.Request {
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.gateway.signingIdentifier)
        let data = try await StatusClient.exchange(.gateway, sessionProof: false, requirement: requirement) { peer, reply in
            peer.gatewayCSR(regenerate, authorization: authorization, reply: reply)
        }
        let result = try JSONDecoder().decode(CSRReply.self, from: data)
        if let error = result.error { throw error }
        guard let request = result.request else { throw CacheSettingsError.csr }
        return request
    }
}
