import Foundation
import Security

public struct FillLimit: Codable, Sendable {
    public static let preferencesDomain = "ch.appfruit.JCDSAssetCache"
    public static let key = "maxConcurrentFills"
    public static let values = 1...256
    public static let defaultMaximum = 10
    public static let brokerIdentifier = "ch.appfruit.jcds-cache.platform.settings-authorization"

    public let effective: Int
    public let local: Int?
    public let isManaged: Bool
    public let managedValueIsInvalid: Bool

    public init(effective: Int, local: Int?, isManaged: Bool, managedValueIsInvalid: Bool) {
        self.effective = effective
        self.local = local
        self.isManaged = isManaged
        self.managedValueIsInvalid = managedValueIsInvalid
    }
}

public enum FillLimitError: String, Error, LocalizedError, Sendable {
    case invalidValue, managed, unauthorized, cancelled, unavailable, persistence

    public var errorDescription: String? {
        switch self {
        case .invalidValue: "Enter a value from 1 to 256."
        case .managed: "This setting is enforced by a configuration profile."
        case .unauthorized: "Administrator authorization was denied."
        case .cancelled: "Administrator authorization was cancelled."
        case .unavailable: "The settings service is unavailable."
        case .persistence: "The helper could not save the setting."
        }
    }
}

@objc public protocol FillLimitAuthorizationProtocol {
    func authorizeDownloadAuthentication(_ action: String, reply: @escaping @Sendable (Data?) -> Void)
    func authorizeFillLimit(_ value: Int, reply: @escaping @Sendable (String?) -> Void)
    func authorizeCSRRegeneration(reply: @escaping @Sendable (String?) -> Void)
    func authorizeCacheSettings(_ change: Data, reply: @escaping @Sendable (String?) -> Void)
    func authorizeCachedPackageRemoval(_ identity: Data, reply: @escaping @Sendable (String?) -> Void)
    func authorizeCacheFolderRepair(reply: @escaping @Sendable (String?) -> Void)
    func authorizeJamfSecret(_ secret: Data, account: String, reply: @escaping @Sendable (String?) -> Void)
}

public enum AdministratorAuthorization {
    private static let right = "system.privilege.admin"

    public static func makeExternalForm() throws -> (AuthorizationRef, Data) {
        var authorization: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &authorization) == errAuthorizationSuccess, let authorization else {
            throw FillLimitError.unauthorized
        }
        let status = copyRights(authorization, flags: [.interactionAllowed, .extendRights])
        var form = AuthorizationExternalForm()
        if status == errAuthorizationSuccess, AuthorizationMakeExternalForm(authorization, &form) == errAuthorizationSuccess {
            return (authorization, withUnsafeBytes(of: &form) { Data($0) })
        }
        AuthorizationFree(authorization, [.destroyRights])
        throw status == errAuthorizationCanceled ? FillLimitError.cancelled : FillLimitError.unauthorized
    }

    public static func allowsWrite(_ data: Data) -> Bool {
        guard data.count == MemoryLayout<AuthorizationExternalForm>.size else { return false }
        var form = AuthorizationExternalForm()
        _ = withUnsafeMutableBytes(of: &form) { data.copyBytes(to: $0) }
        var authorization: AuthorizationRef?
        guard AuthorizationCreateFromExternalForm(&form, &authorization) == errAuthorizationSuccess,
              let authorization else { return false }
        defer { AuthorizationFree(authorization, []) }
        return copyRights(authorization, flags: []) == errAuthorizationSuccess
    }

    private static func copyRights(_ authorization: AuthorizationRef, flags: AuthorizationFlags) -> OSStatus {
        right.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { item in
                var rights = AuthorizationRights(count: 1, items: item)
                return AuthorizationCopyRights(authorization, &rights, nil, flags, nil)
            }
        }
    }
}

public enum FillLimitClient {
    public static func requestChange(_ value: Int, team: String) async throws {
        let connection = NSXPCConnection(serviceName: FillLimit.brokerIdentifier)
        let requirement = try PeerRequirement.developer(team: team, identifier: FillLimit.brokerIdentifier)
        try await send(connection, interface: NSXPCInterface(with: FillLimitAuthorizationProtocol.self),
                       requirement: requirement, timeout: .seconds(120)) { proxy, reply in
            guard let broker = proxy as? FillLimitAuthorizationProtocol else { return false }
            broker.authorizeFillLimit(value, reply: reply)
            return true
        }
    }

    public static func authorizedChange(_ value: Int, authorization: Data, team: String) async throws {
        let connection = NSXPCConnection(machServiceName: Service.helper.machName(sessionProof: false), options: .privileged)
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.helper.signingIdentifier)
        try await send(connection, interface: NSXPCInterface(with: StatusProtocol.self),
                       requirement: requirement, timeout: .seconds(5)) { proxy, reply in
            guard let helper = proxy as? StatusProtocol else { return false }
            helper.setFillLimit(value, authorization: authorization, reply: reply)
            return true
        }
    }

    static func send(
        _ connection: NSXPCConnection, interface: NSXPCInterface, requirement: String, timeout: Duration,
        decodeError: @escaping @Sendable (String) -> any Error = { FillLimitError(rawValue: $0) ?? .unavailable },
        invoke: (Any, @escaping @Sendable (String?) -> Void) -> Bool
    ) async throws {
        connection.remoteObjectInterface = interface
        connection.setCodeSigningRequirement(requirement)
        connection.resume()
        defer { connection.invalidate() }

        let (replies, continuation) = AsyncThrowingStream<Void, Error>.makeStream()
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
            continuation.finish(throwing: FillLimitError.unavailable)
        }
        let invoked = invoke(proxy) { error in
            if let error {
                continuation.finish(throwing: decodeError(error))
            } else {
                continuation.yield(())
                continuation.finish()
            }
        }
        guard invoked else { throw FillLimitError.unavailable }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var iterator = replies.makeAsyncIterator()
                guard try await iterator.next() != nil else { throw FillLimitError.unavailable }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw FillLimitError.unavailable
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}

public enum CacheSettingsClient {
    public static func requestChange(_ change: CacheSettingsChange, team: String) async throws {
        let payload = try PropertyListEncoder().encode(change)
        guard payload.count <= CacheSettingsChange.maximumBytes else { throw CacheSettingsError.invalidValue }
        let connection = NSXPCConnection(serviceName: FillLimit.brokerIdentifier)
        let requirement = try PeerRequirement.developer(team: team, identifier: FillLimit.brokerIdentifier)
        try await FillLimitClient.send(connection, interface: NSXPCInterface(with: FillLimitAuthorizationProtocol.self),
                                       requirement: requirement, timeout: .seconds(120), decodeError: decodeError) { proxy, reply in
            guard let broker = proxy as? FillLimitAuthorizationProtocol else { return false }
            broker.authorizeCacheSettings(payload, reply: reply)
            return true
        }
    }

    public static func authorizedChange(_ payload: Data, authorization: Data, team: String) async throws {
        let connection = NSXPCConnection(machServiceName: Service.helper.machName(sessionProof: false), options: .privileged)
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.helper.signingIdentifier)
        try await FillLimitClient.send(connection, interface: NSXPCInterface(with: StatusProtocol.self),
                                       requirement: requirement, timeout: .seconds(5), decodeError: decodeError) { proxy, reply in
            guard let helper = proxy as? StatusProtocol else { return false }
            helper.setCacheSettings(payload, authorization: authorization, reply: reply)
            return true
        }
    }

    public static func requestCacheFolderRepair(team: String) async throws {
        let connection = NSXPCConnection(serviceName: FillLimit.brokerIdentifier)
        let requirement = try PeerRequirement.developer(team: team, identifier: FillLimit.brokerIdentifier)
        try await FillLimitClient.send(connection, interface: NSXPCInterface(with: FillLimitAuthorizationProtocol.self),
                                       requirement: requirement, timeout: .seconds(120), decodeError: decodeError) { proxy, reply in
            guard let broker = proxy as? FillLimitAuthorizationProtocol else { return false }
            broker.authorizeCacheFolderRepair(reply: reply)
            return true
        }
    }

    public static func authorizedCacheFolderRepair(_ authorization: Data, team: String) async throws {
        let connection = NSXPCConnection(machServiceName: Service.helper.machName(sessionProof: false), options: .privileged)
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.helper.signingIdentifier)
        try await FillLimitClient.send(connection, interface: NSXPCInterface(with: StatusProtocol.self),
                                       requirement: requirement, timeout: .seconds(10), decodeError: decodeError) { proxy, reply in
            guard let helper = proxy as? StatusProtocol else { return false }
            helper.repairCacheFolder(authorization: authorization, reply: reply)
            return true
        }
    }

    public static func requestJamfSecret(_ secret: Data, account: String, team: String) async throws {
        guard validSecret(secret, account: account) else { throw CacheSettingsError.invalidValue }
        let connection = NSXPCConnection(serviceName: FillLimit.brokerIdentifier)
        let requirement = try PeerRequirement.developer(team: team, identifier: FillLimit.brokerIdentifier)
        try await FillLimitClient.send(connection, interface: NSXPCInterface(with: FillLimitAuthorizationProtocol.self),
                                       requirement: requirement, timeout: .seconds(120), decodeError: decodeError) { proxy, reply in
            guard let broker = proxy as? FillLimitAuthorizationProtocol else { return false }
            broker.authorizeJamfSecret(secret, account: account, reply: reply)
            return true
        }
    }

    public static func authorizedJamfSecret(_ secret: Data, account: String, authorization: Data, team: String) async throws {
        let connection = NSXPCConnection(machServiceName: Service.helper.machName(sessionProof: false), options: .privileged)
        let requirement = try PeerRequirement.developer(team: team, identifier: Service.helper.signingIdentifier)
        try await FillLimitClient.send(connection, interface: NSXPCInterface(with: StatusProtocol.self),
                                       requirement: requirement, timeout: .seconds(5), decodeError: decodeError) { proxy, reply in
            guard let helper = proxy as? StatusProtocol else { return false }
            helper.setJamfSecret(secret, account: account, authorization: authorization, reply: reply)
            return true
        }
    }

    public static func validSecret(_ secret: Data, account: String) -> Bool {
        (1...16_384).contains(secret.count) && String(data: secret, encoding: .utf8) != nil
            && !secret.contains(0) && (1...512).contains(account.utf8.count) && !account.utf8.contains(0)
    }

    private static func decodeError(_ code: String) -> any Error {
        CacheSettingsError(rawValue: code) ?? .unavailable
    }
}
