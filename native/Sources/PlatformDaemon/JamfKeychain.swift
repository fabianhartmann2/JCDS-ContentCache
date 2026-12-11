import Foundation
import PlatformIPC
import Security

enum JamfKeychain {
    static let service = "ch.appfruit.JCDSAssetCache.JamfOAuth"
    static let systemPath = "/Library/Keychains/System.keychain"

    static func store(_ secret: Data, account: String, executable: String, keychainPath: String = systemPath) throws {
        guard CacheSettingsClient.validSecret(secret, account: account),
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw CacheSettingsError.invalidValue }
        var keychain: SecKeychain?
        guard SecKeychainOpen(keychainPath, &keychain) == errSecSuccess, let keychain else {
            throw CacheSettingsError.persistence
        }
        // Only the installed helper is allowed to retrieve the secret without UI.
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
