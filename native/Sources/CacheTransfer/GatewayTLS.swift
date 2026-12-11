import CryptoKit
import Foundation
import Network
import PlatformIPC
import Security

struct GatewayTLS: Decodable, Sendable {
    static let systemKeychain = "/Library/Keychains/System.keychain"
    let certificateSHA256: String?
    let certificateBundlePEMBase64: String?
    var requiredDNSNames: [String]?

    struct Resolution {
        let options: NWProtocolTLS.Options
        let certificate: SecCertificate
    }

    func options(keychainPath: String = GatewayTLS.systemKeychain) throws -> NWProtocolTLS.Options {
        try resolve(keychainPath: keychainPath).options
    }

    func resolve(keychainPath: String = GatewayTLS.systemKeychain, csrCertificate: SecCertificate? = nil,
                 trustAnchors: [SecCertificate]? = nil, requestKey: SecKey? = nil) throws -> Resolution {
        let explicit = certificateSHA256?.lowercased()
        if let explicit, explicit.utf8.count != 64 || !explicit.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) { throw GatewayTLSError.fingerprint }
        let certificates = try certificateBundle(matching: explicit)
        let keychain = try LocalTLSIdentity.openKeychain(at: keychainPath)
        if explicit == nil, let issued = certificates.first {
            let expectedKey = requestKey ?? csrCertificate.flatMap(SecCertificateCopyKey)
            guard let expectedKey, Self.sameKey(expectedKey, issued) else { throw GatewayTLSError.key }
            try checkNames(issued)
            var trust: SecTrust?
            guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
                  let trust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { throw GatewayTLSError.chain }
            if let trustAnchors {
                guard SecTrustSetAnchorCertificates(trust, trustAnchors as CFArray) == errSecSuccess,
                      SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { throw GatewayTLSError.chain }
            }
            guard SecTrustEvaluateWithError(trust, nil) else { throw GatewayTLSError.chain }
            try LocalTLSIdentity.importCertificate(issued, into: keychain)
        }
        guard let fingerprint = explicit ?? certificates.first.map(Self.hash) else { throw GatewayTLSError.configuration }
        let (identity, certificate) = try Self.findIdentity(fingerprint: fingerprint, keychain: keychain)
        try checkNames(certificate)
        let networkIdentity = certificates.isEmpty
            ? sec_identity_create(identity)
            : sec_identity_create_with_certificates(identity, certificates as CFArray)
        guard let networkIdentity else { throw GatewayTLSError.identity }
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, networkIdentity)
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(options.securityProtocolOptions, "http/1.1")
        return Resolution(options: options, certificate: certificate)
    }

    static func metadata(_ certificate: SecCertificate, source: TLSIdentityStatus.Certificate.Source) throws -> TLSIdentityStatus.Certificate {
        guard let date = SecCertificateCopyNotValidAfterDate(certificate) as Date? else { throw GatewayTLSError.validity }
        let names = alternativeNames(certificate)
        var commonName: CFString?
        _ = SecCertificateCopyCommonName(certificate, &commonName)
        let subject = (commonName as String?).map { "CN=" + $0 }
        return TLSIdentityStatus.Certificate(source: source, fingerprint: hash(certificate), validUntil: date,
                                             dnsNames: names.dns, ipAddresses: names.ip, subject: subject)
    }

    static func alternativeNames(_ certificate: SecCertificate) -> (dns: [String], ip: [String]) {
        let keys = [kSecOIDSubjectAltName] as CFArray
        guard let values = SecCertificateCopyValues(certificate, keys, nil) as? [String: Any],
              let property = values[kSecOIDSubjectAltName as String] as? [String: Any],
              let entries = property[kSecPropertyKeyValue as String] as? [[String: Any]] else { return ([], []) }
        var dns: [String] = []
        var ip: [String] = []
        for entry in entries {
            guard let label = entry[kSecPropertyKeyLabel as String] as? String,
                  let value = entry[kSecPropertyKeyValue as String] as? String else { continue }
            switch label {
            case "DNS Name": dns.append(value.lowercased())
            case "IP Address": ip.append(value)
            default: break
            }
        }
        return (dns, ip)
    }

    private static func sameKey(_ expected: SecKey, _ certificate: SecCertificate) -> Bool {
        guard let secondKey = SecCertificateCopyKey(certificate),
              let firstBytes = SecKeyCopyExternalRepresentation(expected, nil) as Data?,
              let secondBytes = SecKeyCopyExternalRepresentation(secondKey, nil) as Data? else { return false }
        return firstBytes == secondBytes
    }

    private func checkNames(_ certificate: SecCertificate) throws {
        guard let requiredDNSNames else { return }
        let available = Set(Self.alternativeNames(certificate).dns)
        let missing = requiredDNSNames.filter { !available.contains($0) }
        guard missing.isEmpty else { throw GatewayTLSError.missingDNSNames(missing) }
    }

    static func matchesDNSNames(_ names: [String], certificate: SecCertificate) -> Bool {
        let available = Set(alternativeNames(certificate).dns)
        return names.allSatisfy(available.contains)
    }

    private static func findIdentity(fingerprint: String, keychain: SecKeychain) throws -> (SecIdentity, SecCertificate) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassCertificate,
            kSecMatchSearchList: [keychain],
            kSecMatchLimit: kSecMatchLimitAll,
            kSecReturnRef: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GatewayTLSError.keychain }
        let matches = (result as? [SecCertificate] ?? []).filter { hash($0) == fingerprint }
        guard matches.count == 1, let certificate = matches.first else { throw GatewayTLSError.identity }

        var identity: SecIdentity?
        var key: SecKey?
        guard SecIdentityCreateWithCertificate(keychain, certificate, &identity) == errSecSuccess,
              let identity, SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key else {
            throw GatewayTLSError.identity
        }
        let attributes = SecKeyCopyAttributes(key) as? [String: Any]
        let now = Date()
        guard let start = SecCertificateCopyNotValidBeforeDate(certificate) as Date?,
              let end = SecCertificateCopyNotValidAfterDate(certificate) as Date?, start <= now, now < end else {
            throw GatewayTLSError.validity
        }
        let algorithm = SecKeyAlgorithm.ecdsaSignatureMessageX962SHA256
        let challenge = Data("JCDS Gateway TLS identity verification".utf8) as CFData
        guard attributes?[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
              attributes?[kSecAttrKeySizeInBits as String] as? Int == 256,
              SecKeyIsAlgorithmSupported(key, .sign, algorithm),
              let publicKey = SecCertificateCopyKey(certificate),
              let signature = SecKeyCreateSignature(key, algorithm, challenge, nil),
              SecKeyVerifySignature(publicKey, algorithm, challenge, signature, nil) else {
            throw GatewayTLSError.key
        }
        return (identity, certificate)
    }

    private func certificateBundle(matching fingerprint: String?) throws -> [SecCertificate] {
        guard let certificateBundlePEMBase64 else { return [] }
        guard let data = Data(base64Encoded: certificateBundlePEMBase64),
              let pem = String(data: data, encoding: .utf8) else { throw GatewayTLSError.chain }
        let start = "-----BEGIN CERTIFICATE-----"
        let end = "-----END CERTIFICATE-----"
        let regions = pem.components(separatedBy: start)
        guard regions.count > 1, regions.count <= 9,
              regions[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw GatewayTLSError.chain }
        let certificates = try regions.dropFirst().map { region in
            let parts = region.components(separatedBy: end)
            guard parts.count == 2, parts[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let der = Data(base64Encoded: parts[0].filter { !$0.isWhitespace }),
                  let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw GatewayTLSError.chain }
            return certificate
        }
        guard let leaf = certificates.first, fingerprint == nil || Self.hash(leaf) == fingerprint else { throw GatewayTLSError.chain }
        for (child, issuer) in zip(certificates, certificates.dropFirst()) {
            guard let childIssuer = SecCertificateCopyNormalizedIssuerSequence(child) as Data?,
                  let issuerSubject = SecCertificateCopyNormalizedSubjectSequence(issuer) as Data?,
                  let issuerIssuer = SecCertificateCopyNormalizedIssuerSequence(issuer) as Data?,
                  childIssuer == issuerSubject, issuerSubject != issuerIssuer else { throw GatewayTLSError.chain }
        }
        return certificates
    }

    static func hash(_ certificate: SecCertificate) -> String {
        hex(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
    }
}

enum GatewayTLSError: Error, LocalizedError, Equatable {
    case configuration
    case keychain
    case fingerprint
    case identity
    case key
    case validity
    case chain
    case subjectAlternativeName
    case missingDNSNames([String])

    var errorDescription: String? {
        switch self {
        case .configuration: "Gateway HTTPS requires a configured keychain TLS identity."
        case .keychain: "The gateway TLS keychain is unavailable."
        case .fingerprint: "The TLS certificate fingerprint must contain 64 hexadecimal characters."
        case .identity: "The configured TLS certificate and private key were not found in the selected keychain."
        case .key: "The gateway TLS identity requires an accessible ECDSA P-256 key matching the leaf certificate."
        case .validity: "The configured TLS leaf certificate is outside its validity period."
        case .chain: "The TLS bundle must contain the selected leaf followed by its intermediates."
        case .subjectAlternativeName, .missingDNSNames: "The gateway certificate lacks a required DNS subject alternative name."
        }
    }
}
