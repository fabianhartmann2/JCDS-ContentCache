import Darwin
import Foundation
import Security

/// PKCS #10 and X.509 structures for the gateway's P-256 identity. Security.framework
/// holds the key and performs every signature.
struct TLSRequestEncoding {
    let subject: Data
    let publicKeyInfo: Data
    let extensions: Data

    init(key: SecKey, commonName: String, dnsNames: [String], ipAddresses: [String]) throws {
        guard let publicKey = SecKeyCopyPublicKey(key),
              let bytes = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              bytes.count == 65, bytes.first == 4 else { throw GatewayTLSError.key }
        publicKeyInfo = DER.sequence(DER.sequence(
            DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 1]),
            DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 1, 7])
        ), DER.bitString(bytes))
        subject = DER.sequence(DER.item(0x31, DER.sequence(
            DER.oid([0x55, 4, 3]), DER.item(0x0c, Data(commonName.utf8))
        )))
        let names = dnsNames.map { DER.item(0x82, Data($0.utf8)) }
            + ipAddresses.compactMap { Self.addressBytes($0).map { DER.item(0x87, $0) } }
        let alternativeNames = names.isEmpty ? Data() : DER.sequence(
            DER.oid([0x55, 0x1d, 0x11]),
            DER.item(4, DER.item(0x30, names.reduce(into: Data(), { $0.append($1) }))))
        extensions = DER.sequence(
            alternativeNames,
            DER.sequence(DER.oid([0x55, 0x1d, 0x13]), DER.item(1, Data([0xff])), DER.item(4, DER.sequence())),
            DER.sequence(DER.oid([0x55, 0x1d, 0x0f]), DER.item(1, Data([0xff])), DER.item(4, DER.item(3, Data([7, 0x80])))),
            DER.sequence(DER.oid([0x55, 0x1d, 0x25]), DER.item(4, DER.sequence(DER.oid([0x2b, 6, 1, 5, 5, 7, 3, 1]))))
        )
    }

    func certificationRequest(key: SecKey) throws -> Data {
        let extensionRequest = DER.sequence(
            DER.oid([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 9, 14]), DER.item(0x31, extensions)
        )
        let content = DER.sequence(DER.integer(Data([0])), subject, publicKeyInfo, DER.item(0xa0, extensionRequest))
        return Self.pem(try Self.signed(content, key: key), label: "CERTIFICATE REQUEST")
    }

    func bootstrapCertificate(key: SecKey, now: Date) throws -> Data {
        var serial = UUID().uuid
        let serialBytes = withUnsafeBytes(of: &serial) { Data($0) }
        let content = DER.sequence(
            DER.item(0xa0, DER.integer(Data([2]))), DER.integer(serialBytes), Self.signatureAlgorithm, subject,
            DER.sequence(DER.time(now.addingTimeInterval(-300)), DER.time(now.addingTimeInterval(30 * 86_400))),
            subject, publicKeyInfo, DER.item(0xa3, extensions)
        )
        return try Self.signed(content, key: key)
    }

    static func newPrivateKeyForImport() throws -> Data {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256]
        guard let temporary = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              var bytes = SecKeyCopyExternalRepresentation(temporary, nil) as Data?,
              bytes.count == 97, bytes.first == 4 else { throw GatewayTLSError.key }
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        return DER.sequence(DER.integer(Data([1])), DER.item(4, Data(bytes.suffix(32))),
                            DER.item(0xa0, DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 1, 7])),
                            DER.item(0xa1, DER.bitString(Data(bytes.prefix(65)))))
    }

    static func addressBytes(_ value: String) -> Data? {
        var v4 = in_addr()
        if inet_pton(AF_INET, value, &v4) == 1 { return withUnsafeBytes(of: &v4) { Data($0) } }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, value, &v6) == 1 { return withUnsafeBytes(of: &v6) { Data($0) } }
        return nil
    }

    private static let signatureAlgorithm = DER.sequence(DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 3, 2]))

    private static func signed(_ content: Data, key: SecKey) throws -> Data {
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, content as CFData, nil) as Data?
        else { throw GatewayTLSError.key }
        return DER.sequence(content, signatureAlgorithm, DER.bitString(signature))
    }

    static func pem(_ data: Data, label: String) -> Data {
        let body = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN \(label)-----\n\(body)\n-----END \(label)-----\n".utf8)
    }
}

private enum DER {
    static func sequence(_ fields: Data...) -> Data {
        item(0x30, fields.reduce(into: Data(), { $0.append($1) }))
    }

    static func oid(_ bytes: [UInt8]) -> Data { item(6, Data(bytes)) }
    static func bitString(_ bytes: Data) -> Data { item(3, Data([0]) + bytes) }

    static func integer(_ bytes: Data) -> Data {
        var positive = Data(bytes.drop(while: { $0 == 0 }))
        if positive.isEmpty || positive[0] & 0x80 != 0 { positive.insert(0, at: 0) }
        return item(2, positive)
    }

    static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.calendar = Calendar(identifier: .gregorian)
        let year = formatter.calendar.component(.year, from: date)
        let utc = (1950...2049).contains(year)
        formatter.dateFormat = utc ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
        return item(utc ? 0x17 : 0x18, Data(formatter.string(from: date).utf8))
    }

    static func item(_ tag: UInt8, _ content: Data) -> Data {
        if content.count < 128 { return Data([tag, UInt8(content.count)]) + content }
        var length: [UInt8] = []
        var count = content.count
        while count > 0 {
            length.insert(UInt8(count & 0xff), at: 0)
            count >>= 8
        }
        return Data([tag, 0x80 | UInt8(length.count)] + length) + content
    }
}
