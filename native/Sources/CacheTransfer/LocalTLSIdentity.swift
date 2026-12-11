import CryptoKit
import Darwin
import Foundation
import PlatformIPC
import Security
import OSLog

struct LocalTLSIdentity {
    private static let access = NSLock()
    static let directory = "/Library/Application Support/ch.appfruit.jcds-cache/tls"
    private static let defaultCommonName = "JCDS Cache"
    private static let keyLabel = "ch.appfruit.JCDSAssetCache.GatewayTLS.P256"
    let keychainPath: String
    let directory: String
    let executable: String

    init(keychainPath: String = GatewayTLS.systemKeychain, directory: String = directory,
         executable: String = Bundle.main.executableURL?.path ?? "") {
        self.keychainPath = keychainPath
        self.directory = directory
        self.executable = executable
    }

    struct Prepared {
        let certificate: SecCertificate
        let request: TLSIdentityStatus.Request
    }

    func request(hostname: String?, dns: [String], regenerate: Bool = false,
                 at now: Date = .now) throws -> TLSIdentityStatus.Request {
        try Self.access.withLock {
            let (key, _) = try signingKey()
            let subject = try Self.subject(hostname: hostname, dns: dns)
            let encoding = try TLSRequestEncoding(key: key, commonName: subject.commonName,
                                                  dnsNames: subject.names, ipAddresses: [])
            let fingerprint = hex(SHA256.hash(data: encoding.publicKeyInfo))
            let url = URL(fileURLWithPath: directory + "/jcds-cache.csr")
            let metadata = URL(fileURLWithPath: directory + "/csr-metadata.plist")
            if !regenerate, let bytes = read(metadata),
               let saved = try? PropertyListDecoder().decode(TLSIdentityStatus.Request.self, from: bytes),
               saved.dnsNames == subject.names, saved.ipAddresses.isEmpty, saved.commonName == subject.commonName,
               saved.publicKeyFingerprint == fingerprint {
                if read(url) != saved.pem { try write(saved.pem, to: url) }
                return saved
            }
            let csr = try encoding.certificationRequest(key: key)
            let request = TLSIdentityStatus.Request(path: url.path, pem: csr, createdAt: now,
                                                    publicKeyFingerprint: fingerprint, dnsNames: subject.names,
                                                    ipAddresses: [], commonName: subject.commonName)
            try write(csr, to: url)
            try write(PropertyListEncoder().encode(request), to: metadata)
            Logger(subsystem: "ch.appfruit.jcds-cache.platform", category: "tls")
                .notice("Created DNS CSR, public key SHA-256 \(fingerprint, privacy: .public), CSR SHA-256 \(hex(SHA256.hash(data: csr)), privacy: .public)")
            return request
        }
    }

    func publicKey() throws -> SecKey {
        try Self.access.withLock {
            guard let publicKey = SecKeyCopyPublicKey(try signingKey().0) else { throw GatewayTLSError.key }
            return publicKey
        }
    }

    func prepare(hostname: String? = nil, dns: [String], address: String, at now: Date = .now) throws -> Prepared {
        let request = try request(hostname: hostname, dns: dns, at: now)
        return Prepared(certificate: try bootstrap(hostname: hostname, dns: dns, address: address, at: now), request: request)
    }

    func bootstrap(hostname: String?, dns: [String], address: String, at now: Date = .now) throws -> SecCertificate {
        try Self.access.withLock {
            let (key, keychain) = try signingKey()
            let subject = try Self.subject(hostname: hostname, dns: dns)
            let names = Set(subject.names).union(["localhost"]).sorted()
            var addresses = ["127.0.0.1", "::1"]
            if !addresses.contains(address), address != "0.0.0.0", address != "::",
               TLSRequestEncoding.addressBytes(address) != nil { addresses.append(address) }
            let encoding = try TLSRequestEncoding(key: key, commonName: subject.commonName,
                                                  dnsNames: names, ipAddresses: addresses)
            let description = BootstrapNames(commonName: subject.commonName, dns: names, ip: addresses,
                                             publicKey: encoding.publicKeyInfo)
            let descriptionURL = URL(fileURLWithPath: directory + "/bootstrap-metadata.plist")
            let certificateURL = URL(fileURLWithPath: directory + "/bootstrap.der")
            let previous = read(certificateURL).flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            if let previous, matchesBootstrap(previous, description: description, at: descriptionURL),
               let expiration = SecCertificateCopyNotValidAfterDate(previous) as Date?,
               expiration.timeIntervalSince(now) > 86_400 {
                try Self.importCertificate(previous, into: keychain)
                try publishBootstrap(previous)
                return previous
            }
            let der = try encoding.bootstrapCertificate(key: key, now: now)
            guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw GatewayTLSError.identity }
            try Self.importCertificate(certificate, into: keychain)
            try write(der, to: certificateURL)
            try publishBootstrap(certificate)
            try write(PropertyListEncoder().encode(description), to: descriptionURL)
            if let previous {
                let old: [CFString: Any] = [
                    kSecClass: kSecClassCertificate, kSecValueRef: previous, kSecMatchSearchList: [keychain],
                ]
                _ = SecItemDelete(old as CFDictionary)
            }
            return certificate
        }
    }

    private func matchesBootstrap(_ certificate: SecCertificate, description: BootstrapNames, at url: URL) -> Bool {
        if let saved = read(url) {
            return (try? PropertyListDecoder().decode(BootstrapNames.self, from: saved)) == description
        }
        guard let info = try? GatewayTLS.metadata(certificate, source: .bootstrap) else { return false }
        return info.subject == "CN=" + description.commonName && Set(info.dnsNames) == Set(description.dns)
            && Set(info.ipAddresses.compactMap(TLSRequestEncoding.addressBytes))
                == Set(description.ip.compactMap(TLSRequestEncoding.addressBytes))
    }

    private struct BootstrapNames: Codable, Equatable {
        let commonName: String
        let dns: [String]
        let ip: [String]
        let publicKey: Data
    }

    private static func subject(hostname: String?, dns: [String]) throws -> (commonName: String, names: [String]) {
        let hostname = hostname?.lowercased()
        let names = Set((dns + [hostname].compactMap { $0 }).map { $0.lowercased() }).sorted()
        guard names.count <= 100, names.allSatisfy({ $0 == "localhost" || JamfConnection.isDNSName($0) })
        else { throw GatewayTLSError.subjectAlternativeName }
        return (hostname.flatMap { $0.utf8.count <= 64 ? $0 : nil } ?? defaultCommonName, names)
    }

    private func signingKey() throws -> (SecKey, SecKeychain) {
        try Self.prepareDirectory(URL(fileURLWithPath: directory).deletingLastPathComponent().path)
        try Self.prepareDirectory(directory)
        let keychain = try openKeychain()
        return (try loadOrCreateKey(keychain), keychain)
    }

    private func publishBootstrap(_ certificate: SecCertificate) throws {
        let url = URL(fileURLWithPath: directory + "/jcds-cache-bootstrap.pem")
        let pem = TLSRequestEncoding.pem(SecCertificateCopyData(certificate) as Data, label: "CERTIFICATE")
        if read(url) != pem { try write(pem, to: url) }
    }

    static func importCertificate(_ certificate: SecCertificate, into keychain: SecKeychain) throws {
        let status = SecCertificateAddToKeychain(certificate, keychain)
        guard status == errSecSuccess || status == errSecDuplicateItem else { throw GatewayTLSError.keychain }
    }

    func openKeychain() throws -> SecKeychain {
        try Self.openKeychain(at: keychainPath)
    }

    static func openKeychain(at path: String) throws -> SecKeychain {
        var keychain: SecKeychain?
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess,
              SecKeychainOpen(path, &keychain) == errSecSuccess, let keychain else { throw GatewayTLSError.keychain }
        return keychain
    }

    private func loadOrCreateKey(_ keychain: SecKeychain) throws -> SecKey {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey, kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecAttrLabel: Self.keyLabel,
            kSecMatchSearchList: [keychain], kSecMatchLimit: kSecMatchLimitOne, kSecReturnRef: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let result, CFGetTypeID(result) == SecKeyGetTypeID() {
            return result as! SecKey
        }
        guard status == errSecItemNotFound, !executable.isEmpty else { throw GatewayTLSError.keychain }
        var trusted: SecTrustedApplication?
        var access: SecAccess?
        guard SecTrustedApplicationCreateFromPath(executable, &trusted) == errSecSuccess, let trusted,
              SecAccessCreate(Self.keyLabel as CFString, [trusted] as CFArray, &access) == errSecSuccess, let access
        else { throw GatewayTLSError.keychain }
        // SecItemImport is the file-based keychain operation that explicitly
        // omits the extractable flag. The one-time input stays in memory.
        var encoded = try TLSRequestEncoding.newPrivateKeyForImport()
        defer { encoded.resetBytes(in: 0..<encoded.count) }
        var format = SecExternalFormat.formatOpenSSL
        var type = SecExternalItemType.itemTypePrivateKey
        let privateFlags = [kSecAttrIsPermanent, kSecAttrIsSensitive] as CFArray
        let signingUsage = [kSecAttrCanSign] as CFArray
        var parameters = SecItemImportExportKeyParameters()
        parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
        parameters.accessRef = Unmanaged.passUnretained(access)
        parameters.keyAttributes = Unmanaged.passUnretained(privateFlags)
        parameters.keyUsage = Unmanaged.passUnretained(signingUsage)
        var imported: CFArray?
        let created = SecItemImport(encoded as CFData, nil, &format, &type, [], &parameters, keychain, &imported)
        guard created == errSecSuccess, let key = (imported as? [SecKey])?.first else { throw GatewayTLSError.key }
        let exactKey: [CFString: Any] = [kSecClass: kSecClassKey, kSecValueRef: key, kSecMatchSearchList: [keychain]]
        guard SecItemUpdate(exactKey as CFDictionary, [kSecAttrLabel: Self.keyLabel] as CFDictionary) == errSecSuccess else {
            _ = SecItemDelete(exactKey as CFDictionary)
            throw GatewayTLSError.keychain
        }
        return key
    }

    private static func prepareDirectory(_ path: String) throws {
        var info = stat()
        guard mkdir(path, 0o755) == 0 || errno == EEXIST,
              lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid(),
              (info.st_mode & 0o022) == 0 else { throw GatewayTLSError.keychain }
    }

    private func read(_ url: URL) -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              info.st_size > 0, info.st_size <= 32_768 else { return nil }
        return try? Data(contentsOf: url)
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        guard chmod(url.path, 0o644) == 0 else { throw GatewayTLSError.keychain }
    }
}
