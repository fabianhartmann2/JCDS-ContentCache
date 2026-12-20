import Darwin
import Foundation
import PlatformIPC
import Security

final class AuthorizationService: NSObject, NSXPCListenerDelegate, FillLimitAuthorizationProtocol, @unchecked Sendable {
    private let team: String
    private let caller: String

    init(team: String, caller: String) {
        self.team = team
        self.caller = caller
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(caller)
        connection.exportedInterface = NSXPCInterface(with: FillLimitAuthorizationProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func authorizeFillLimit(_ value: Int, reply: @escaping @Sendable (String?) -> Void) {
        guard FillLimit.values.contains(value) else { reply(FillLimitError.invalidValue.rawValue); return }
        Task.detached { [team] in
            do {
                let (reference, form) = try AdministratorAuthorization.makeExternalForm()
                defer { AuthorizationFree(reference, [.destroyRights]) }
                try await FillLimitClient.authorizedChange(value, authorization: form, team: team)
                reply(nil)
            } catch let error as FillLimitError {
                reply(error.rawValue)
            } catch {
                reply(FillLimitError.unavailable.rawValue)
            }
        }
    }

    func authorizeCSRRegeneration(reply: @escaping @Sendable (String?) -> Void) {
        Task.detached { [team] in
            do {
                let (reference, form) = try AdministratorAuthorization.makeExternalForm()
                defer { AuthorizationFree(reference, [.destroyRights]) }
                _ = try await CSRClient.request(team: team, regenerate: true, authorization: form)
                reply(nil)
            } catch let error as CacheSettingsError {
                reply(error.rawValue)
            } catch let error as FillLimitError {
                reply(error.rawValue)
            } catch {
                reply(CacheSettingsError.unavailable.rawValue)
            }
        }
    }

    func authorizeCacheSettings(_ change: Data, reply: @escaping @Sendable (String?) -> Void) {
        guard change.count <= CacheSettingsChange.maximumBytes else {
            reply(CacheSettingsError.invalidValue.rawValue)
            return
        }
        Task.detached { [team] in
            do {
                let (reference, form) = try AdministratorAuthorization.makeExternalForm()
                defer { AuthorizationFree(reference, [.destroyRights]) }
                try await CacheSettingsClient.authorizedChange(change, authorization: form, team: team)
                reply(nil)
            } catch let error as CacheSettingsError {
                reply(error.rawValue)
            } catch let error as FillLimitError {
                reply(CacheSettingsError(rawValue: error.rawValue)?.rawValue ?? CacheSettingsError.unavailable.rawValue)
            } catch {
                reply(CacheSettingsError.unavailable.rawValue)
            }
        }
    }

    func authorizeCachedPackageRemoval(_ identity: Data, reply: @escaping @Sendable (String?) -> Void) {
        guard identity.count <= CachedPackageIdentity.maximumEncodedBytes else {
            reply(CachedPackageError.invalidPackage.rawValue)
            return
        }
        Task.detached { [team] in
            do {
                let (reference, form) = try AdministratorAuthorization.makeExternalForm()
                defer { AuthorizationFree(reference, [.destroyRights]) }
                try await CachedPackageClient.authorizedRemoval(identity, authorization: form, team: team)
                reply(nil)
            } catch let error as CachedPackageError {
                reply(error.rawValue)
            } catch let error as FillLimitError {
                reply(CachedPackageError(rawValue: error.rawValue)?.rawValue ?? CachedPackageError.unavailable.rawValue)
            } catch {
                reply(CachedPackageError.unavailable.rawValue)
            }
        }
    }

    func authorizeCacheFolderRepair(reply: @escaping @Sendable (String?) -> Void) {
        Task.detached { [team] in
            do {
                let (reference, form) = try AdministratorAuthorization.makeExternalForm()
                defer { AuthorizationFree(reference, [.destroyRights]) }
                try await CacheSettingsClient.authorizedCacheFolderRepair(form, team: team)
                reply(nil)
            } catch let error as CacheSettingsError {
                reply(error.rawValue)
            } catch let error as FillLimitError {
                reply(CacheSettingsError(rawValue: error.rawValue)?.rawValue ?? CacheSettingsError.unavailable.rawValue)
            } catch {
                reply(CacheSettingsError.unavailable.rawValue)
            }
        }
    }

    func authorizeDownloadAuthentication(_ action: String, reply: @escaping @Sendable (Data?) -> Void) {
        guard let action = DownloadAuthenticationAction(rawValue: action) else {
            reply(try? JSONEncoder().encode(DownloadAuthenticationReply(problem: .invalidState)))
            return
        }
        Task.detached { [team] in
            do {
                let (reference, form) = try AdministratorAuthorization.makeExternalForm()
                defer { AuthorizationFree(reference, [.destroyRights]) }
                reply(try await DownloadAuthenticationClient.authorized(action, authorization: form, team: team))
            } catch {
                let problem: DownloadAuthenticationReply.Problem = (error as? FillLimitError) == .cancelled ? .cancelled : .unavailable
                reply(try? JSONEncoder().encode(DownloadAuthenticationReply(problem: problem)))
            }
        }
    }

    func authorizeJamfSecret(_ secret: Data, account: String, reply: @escaping @Sendable (String?) -> Void) {
        guard CacheSettingsClient.validSecret(secret, account: account) else {
            reply(CacheSettingsError.invalidValue.rawValue)
            return
        }
        Task.detached { [team] in
            do {
                let (reference, form) = try AdministratorAuthorization.makeExternalForm()
                defer { AuthorizationFree(reference, [.destroyRights]) }
                try await CacheSettingsClient.authorizedJamfSecret(secret, account: account, authorization: form, team: team)
                reply(nil)
            } catch let error as CacheSettingsError {
                reply(error.rawValue)
            } catch let error as FillLimitError {
                reply(CacheSettingsError(rawValue: error.rawValue)?.rawValue ?? CacheSettingsError.unavailable.rawValue)
            } catch {
                reply(CacheSettingsError.unavailable.rawValue)
            }
        }
    }

}

guard geteuid() != 0,
      let team = Bundle.main.object(forInfoDictionaryKey: "JCDSDeveloperTeam") as? String,
      let caller = try? PeerRequirement.developer(team: team, identifier: Prototype.appIdentifier) else {
    exit(EXIT_FAILURE)
}
let service = AuthorizationService(team: team, caller: caller)
let listener = NSXPCListener.service()
listener.delegate = service
withExtendedLifetime(service) {
    listener.resume()
    dispatchMain()
}
