import Foundation
import PlatformIPC
import Security
import Testing
@testable import CacheTransfer
@testable import PlatformDaemon

struct TLSIdentityTests {
    @Test func issuesNonExportableBootstrapAndStableCSR() throws {
        try withKeychain { path, directory in
            let identity = LocalTLSIdentity(keychainPath: path, directory: directory.appendingPathComponent("tls").path)
            let hostname = "cache.example.invalid"
            let legacy = try identity.prepare(dns: [hostname], address: "127.0.0.1")
            let metadata = TLSIdentityStatus.Request(path: legacy.request.path, pem: legacy.request.pem,
                                                     createdAt: legacy.request.createdAt,
                                                     publicKeyFingerprint: legacy.request.publicKeyFingerprint,
                                                     dnsNames: legacy.request.dnsNames, ipAddresses: legacy.request.ipAddresses)
            try PropertyListEncoder().encode(metadata)
                .write(to: URL(fileURLWithPath: identity.directory + "/csr-metadata.plist"))
            let prepared = try identity.prepare(hostname: "CACHE.example.invalid", dns: [hostname], address: "127.0.0.1")
            let previous = try identity.prepare(hostname: hostname, dns: [hostname], address: "127.0.0.1")
            #expect(try GatewayTLS.metadata(legacy.certificate, source: .bootstrap).subject == "CN=JCDS Cache")
            #expect(try GatewayTLS.metadata(prepared.certificate, source: .bootstrap).subject == "CN=cache.example.invalid")
            #expect(prepared.request.commonName == hostname)
            #expect(legacy.request.dnsNames == prepared.request.dnsNames)
            #expect(legacy.request.publicKeyFingerprint == prepared.request.publicKeyFingerprint)
            #expect(legacy.request.pem != prepared.request.pem)
            #expect(prepared.request.pem == previous.request.pem)
            #expect(prepared.request.dnsNames == ["cache.example.invalid"])
            #expect(prepared.request.ipAddresses.isEmpty)
            #expect(GatewayTLS.hash(prepared.certificate) == GatewayTLS.hash(previous.certificate))

            let certificate = prepared.certificate
            let fingerprint = GatewayTLS.hash(certificate)
            let gateway = GatewayTLS(certificateSHA256: fingerprint, certificateBundlePEMBase64: nil,
                                     requiredDNSNames: ["cache.example.invalid"])
            let selected = try gateway.resolve(keychainPath: path)
            #expect(GatewayTLS.hash(selected.certificate) == fingerprint)
            let keychain = try identity.openKeychain()
            var secIdentity: SecIdentity?
            #expect(SecIdentityCreateWithCertificate(keychain, certificate, &secIdentity) == errSecSuccess)
            var privateKey: SecKey?
            #expect(SecIdentityCopyPrivateKey(try #require(secIdentity), &privateKey) == errSecSuccess)
            #expect(SecKeyCopyExternalRepresentation(try #require(privateKey), nil) == nil)

            let tool = Process()
            let output = Pipe()
            tool.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            tool.arguments = ["req", "-in", prepared.request.path, "-verify", "-noout", "-subject", "-nameopt", "RFC2253"]
            tool.standardOutput = output
            tool.standardError = output
            try tool.run()
            let verification = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            tool.waitUntilExit()
            #expect(tool.terminationStatus == 0)
            #expect(verification.localizedCaseInsensitiveContains("verify OK"))
            #expect(verification.contains("CN=cache.example.invalid"))

            let regenerated = try identity.request(hostname: hostname, dns: [], regenerate: true)
            #expect(regenerated.pem != prepared.request.pem)
            #expect(regenerated.publicKeyFingerprint == prepared.request.publicKeyFingerprint)
            let unchangedBootstrap = try identity.bootstrap(hostname: hostname, dns: [], address: "127.0.0.1")
            #expect(GatewayTLS.hash(unchangedBootstrap) == fingerprint)

            let refreshed = try identity.prepare(hostname: "another.example.invalid", dns: [], address: "127.0.0.1")
            #expect(refreshed.request.pem != prepared.request.pem)
            #expect(refreshed.request.publicKeyFingerprint == prepared.request.publicKeyFingerprint)
            #expect(refreshed.request.dnsNames == ["another.example.invalid"])
            #expect(GatewayTLS.hash(refreshed.certificate) != fingerprint)
        }
    }

    @Test func selectsABundleIssuedForTheLocalCSR() throws {
        try withKeychain { path, directory in
            let local = LocalTLSIdentity(keychainPath: path, directory: directory.appendingPathComponent("tls").path)
            let prepared = try local.prepare(dns: ["cache.example.invalid"], address: "127.0.0.1")
            try openssl(directory, "req", "-new", "-x509", "-newkey", "rsa:2048",
                        "-nodes", "-days", "2", "-subj", "/CN=Isolated JCDS Test CA", "-keyout", "ca.key", "-out", "ca.pem",
                        "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign,cRLSign",
                        "-addext", "subjectKeyIdentifier=hash")
            let extensionFile = directory.appendingPathComponent("leaf.ext")
            let extensions = """
                subjectAltName=DNS:cache.example.invalid,IP:127.0.0.1
                basicConstraints=critical,CA:FALSE
                keyUsage=critical,digitalSignature
                extendedKeyUsage=serverAuth
                subjectKeyIdentifier=hash
                authorityKeyIdentifier=keyid,issuer
                """
            try Data(extensions.utf8).write(to: extensionFile)
            try openssl(directory, "x509", "-req", "-in", prepared.request.path, "-CA", "ca.pem", "-CAkey", "ca.key",
                        "-set_serial", "42", "-days", "2", "-extfile", "leaf.ext", "-out", "leaf.pem")
            try openssl(directory, "verify", "-CAfile", "ca.pem", "leaf.pem")
            try openssl(directory, "x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
            let caDER = try Data(contentsOf: directory.appendingPathComponent("ca.der"))
            let ca = try #require(SecCertificateCreateWithData(nil, caDER as CFData))
            let pem = try Data(contentsOf: directory.appendingPathComponent("leaf.pem"))
            let managed = GatewayTLS(certificateSHA256: nil, certificateBundlePEMBase64: pem.base64EncodedString(),
                                     requiredDNSNames: ["cache.example.invalid"])
            #expect(throws: GatewayTLSError.chain) {
                try managed.resolve(keychainPath: path, csrCertificate: prepared.certificate)
            }
            let updated = try local.prepare(hostname: "cache.example.invalid", dns: [], address: "127.0.0.1")
            #expect(updated.request.publicKeyFingerprint == prepared.request.publicKeyFingerprint)
            let signed = try managed.resolve(keychainPath: path, csrCertificate: updated.certificate, trustAnchors: [ca])
            #expect(GatewayTLS.hash(signed.certificate) != GatewayTLS.hash(prepared.certificate))
            let awaiting = GatewayTLS(certificateSHA256: nil, certificateBundlePEMBase64: pem.base64EncodedString(),
                                      requiredDNSNames: ["cache-new.example.invalid"])
            let signingKey = try local.publicKey()
            #expect(throws: GatewayTLSError.missingDNSNames(["cache-new.example.invalid"])) {
                try awaiting.resolve(keychainPath: path, trustAnchors: [ca], requestKey: signingKey)
            }
            #expect(try managed.resolve(keychainPath: path, trustAnchors: [ca], requestKey: signingKey).certificate == signed.certificate)
            #expect(GatewayTLS.alternativeNames(signed.certificate).dns == ["cache.example.invalid"])
        }
    }

    private func openssl(_ directory: URL, _ arguments: String...) throws {
        let tool = Process()
        let output = Pipe()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        tool.currentDirectoryURL = directory
        tool.arguments = arguments
        tool.standardOutput = output
        tool.standardError = output
        try tool.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        tool.waitUntilExit()
        try #require(tool.terminationStatus == 0, Comment(rawValue: text))
    }

    @Test func credentialWriterCanAddAndChangeAnItemInAnExplicitKeychain() throws {
        try withKeychain { path, _ in
            let executable = try #require(Bundle.main.executableURL?.path)
            let account = "fixture-account"
            try JamfKeychain.store(Data("fixture-original".utf8), account: account, executable: executable, keychainPath: path)
            try JamfKeychain.store(Data("fixture-updated".utf8), account: account, executable: executable, keychainPath: path)
            let keychain = try LocalTLSIdentity.openKeychain(at: path)
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword, kSecAttrService: JamfKeychain.service, kSecAttrAccount: account,
                kSecMatchSearchList: [keychain], kSecReturnData: true,
            ]
            var result: CFTypeRef?
            #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
            #expect(result as? Data == Data("fixture-updated".utf8))
        }
    }

    private func withKeychain(_ test: (String, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-keychain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("test.keychain").path
        let password = UUID().uuidString
        var keychain: SecKeychain?
        let result = password.withCString {
            SecKeychainCreate(path, UInt32(password.utf8.count), $0, false, nil, &keychain)
        }
        #expect(result == errSecSuccess)
        let created = try #require(keychain)
        defer { SecKeychainDelete(created) }
        try test(path, directory)
    }
}
