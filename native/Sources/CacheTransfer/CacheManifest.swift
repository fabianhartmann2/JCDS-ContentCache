import CryptoKit
import Foundation

enum CacheError: Error, LocalizedError, Sendable {
    case invalidManifest
    case invalidPackagePath
    case invalidStore
    case fillFailed
    case fillTimedOut
    case invalidMetadata
    case invalidPolicy

    var errorDescription: String? {
        switch self {
        case .invalidManifest: "Invalid loopback cache manifest."
        case .invalidPackagePath: "Invalid package path."
        case .invalidStore: "Invalid or unavailable cache store."
        case .fillFailed: "Package fill failed."
        case .fillTimedOut: "Timed out waiting for package data."
        case .invalidMetadata: "Invalid package metadata."
        case .invalidPolicy: "Invalid cache storage or fill policy."
        }
    }
}

struct CacheManifest: Decodable, Sendable {
    let cacheRoot: String
    let listenPort: Int
    let packages: [ResolvedPackage]
    let tls: GatewayTLS?
    let cachePolicy: CachePolicy?

    static func load(path: String) throws -> Self {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let manifest = try JSONDecoder().decode(Self.self, from: data)
            guard manifest.cacheRoot.hasPrefix("/"), !manifest.cacheRoot.utf8.contains(0),
                  (0...65535).contains(manifest.listenPort), !manifest.packages.isEmpty else {
                throw CacheError.invalidManifest
            }
            var names = Set<String>()
            for package in manifest.packages {
                guard names.insert(package.spec.name).inserted, DownloadPolicy.loopback.allows(package.upstream),
                      package.upstream.password == nil, package.upstream.fragment == nil,
                      package.upstream.query == nil else { throw CacheError.invalidManifest }
            }
            return manifest
        } catch {
            throw CacheError.invalidManifest
        }
    }

}

struct ResolvedPackage: Decodable, Sendable {
    let spec: PackageSpec
    let upstream: URL

    init(spec: PackageSpec, upstream: URL) {
        self.spec = spec
        self.upstream = upstream
    }

    init(from decoder: Decoder) throws {
        spec = try PackageSpec(from: decoder)
        upstream = try decoder.container(keyedBy: CodingKeys.self).decode(URL.self, forKey: .upstream)
    }

    private enum CodingKeys: String, CodingKey { case upstream }
}

struct PackageSpec: Codable, Equatable, Sendable {
    let name: String
    let length: Int64
    let sha3: String
    let storeKey: String

    private enum CodingKeys: String, CodingKey { case name, length, sha3 }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(name: values.decode(String.self, forKey: .name),
                      length: values.decode(Int64.self, forKey: .length),
                      sha3: values.decode(String.self, forKey: .sha3))
    }

    init(name: String, length: Int64, sha3: String) throws {
        guard PackagePath.isValidFilename(name), length > 0, sha3.utf8.count == 128,
              sha3.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw CacheError.invalidMetadata
        }
        self.name = name
        self.length = length
        self.sha3 = sha3.lowercased()
        // The digest and size identify the catalog revision; hashing the name also avoids APFS case aliases.
        storeKey = hex(SHA256.hash(data: Data("\(name)\0\(length)\0\(self.sha3)".utf8)))
    }

    var etag: String { "\"\(sha3)\"" }

    static func nameKey(_ name: String) -> String { hex(SHA256.hash(data: Data(name.utf8))) }
}

enum PackagePath {
    static func filename(from target: String) throws -> String {
        guard !target.contains("?"), !target.contains("#") else { throw CacheError.invalidPackagePath }
        let prefix = target.hasPrefix("/Packages/") ? "/Packages/" : "/packages/"
        guard target.hasPrefix(prefix),
              let name = target.dropFirst(prefix.count).removingPercentEncoding,
              isValidFilename(name) else { throw CacheError.invalidPackagePath }
        return name
    }

    static func isValidFilename(_ filename: String) -> Bool {
        let bytes = filename.utf8
        guard (5...255).contains(bytes.count), filename.hasSuffix(".pkg"),
              let first = bytes.first, isAlphanumeric(first) else { return false }
        let extra = "._+() -".utf8
        return bytes.dropFirst().allSatisfy { isAlphanumeric($0) || extra.contains($0) }
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}

func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}
