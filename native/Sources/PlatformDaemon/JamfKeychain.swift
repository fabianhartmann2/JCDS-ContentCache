import Foundation
import PlatformIPC
import Security

enum JamfKeychain {
    static let service = "ch.appfruit.JCDSAssetCache.JamfOAuth"

    static func store(_ secret: Data, account: String, executable: String, keychainPath: String = SystemCredentialKeychain.systemPath) throws {
        guard CacheSettingsClient.validSecret(secret, account: account) else { throw CacheSettingsError.invalidValue }
        try SystemCredentialKeychain.store(secret, service: service, account: account, executable: executable,
                                           keychainPath: keychainPath)
    }
}

enum SystemCredentialKeychain {
    static let systemPath = "/Library/Keychains/System.keychain"

    static func read(service: String, account: String, keychainPath: String = systemPath) throws -> Data? {
        let keychain = try open(keychainPath)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
            kSecMatchSearchList: [keychain], kSecMatchLimit: kSecMatchLimitOne, kSecReturnData: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw StorageFailure(operation: "read", status: status)
        }
        return data
    }

    private static func open(_ path: String) throws -> SecKeychain {
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw CacheSettingsError.persistence }
        var keychain: SecKeychain?
        guard SecKeychainOpen(path, &keychain) == errSecSuccess, let keychain else { throw CacheSettingsError.persistence }
        return keychain
    }

    static func store(_ secret: Data, service: String, account: String, executable: String,
                      keychainPath: String = systemPath) throws {
        let keychain = try open(keychainPath)
        // Bind access to the installed daemon that owns this credential.
        var trusted: SecTrustedApplication?
        var access: SecAccess?
        guard SecTrustedApplicationCreateFromPath(executable, &trusted) == errSecSuccess, let trusted,
              SecAccessCreate(service as CFString, [trusted] as CFArray, &access) == errSecSuccess,
              let access else { throw CacheSettingsError.persistence }
        let insertion: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
            kSecUseKeychain: keychain, kSecAttrAccess: access, kSecValueData: secret,
        ]
        let added = SecItemAdd(insertion as CFDictionary, nil)
        if added == errSecDuplicateItem {
            var item: SecKeychainItem?
            let found = service.withCString { serviceName in
                account.withCString { username in
                    SecKeychainFindGenericPassword(keychain, UInt32(service.utf8.count), serviceName,
                                                  UInt32(account.utf8.count), username, nil, nil, &item)
                }
            }
            guard found == errSecSuccess, let item else { throw StorageFailure(operation: "lookup", status: found) }
            let updated = secret.withUnsafeBytes { bytes in
                SecKeychainItemModifyAttributesAndData(item, nil, UInt32(bytes.count), bytes.baseAddress)
            }
            // Preserve the ACL already set on the existing file-based keychain item.
            guard updated == errSecSuccess else { throw StorageFailure(operation: "update", status: updated) }
        } else if added != errSecSuccess {
            throw StorageFailure(operation: "add", status: added)
        }
    }

    struct StorageFailure: Error {
        let operation: String
        let status: OSStatus
    }
}
