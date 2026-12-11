import Darwin
import Foundation
import PlatformIPC

enum DownloadPolicy: Sendable {
    case loopback
    case https(Set<String>)

    func allows(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil, url.fragment == nil, let host = url.host?.lowercased() else {
            return false
        }
        switch self {
        case .loopback:
            return url.scheme == "http" && host == "127.0.0.1" && (1...65535).contains(url.port ?? 0)
        case .https(let hosts):
            return url.scheme == "https" && (url.port == nil || url.port == 443) && hosts.contains(host)
        }
    }

    func validateDestination(_ url: URL) throws {
        guard allows(url), let host = url.host else { throw JamfAPIError.rejectedDestination }
        if case .loopback = self { return }
        var info: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, nil, &hints, &info) == 0, let info else { throw JamfAPIError.unavailable }
        defer { freeaddrinfo(info) }
        var node: UnsafeMutablePointer<addrinfo>? = info
        while let address = node {
            guard Self.isPublic(address.pointee) else { throw JamfAPIError.rejectedDestination }
            node = address.pointee.ai_next
        }
    }

    static func isPublic(_ info: addrinfo) -> Bool {
        guard let address = info.ai_addr else { return false }
        if info.ai_family == AF_INET {
            let value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let first = value >> 24
            let second = (value >> 16) & 255
            let third = (value >> 8) & 255
            return first > 0 && first < 224 && first != 10 && first != 127 &&
                !(first == 100 && (64...127).contains(second)) &&
                !(first == 169 && second == 254) &&
                !(first == 172 && (16...31).contains(second)) &&
                !(first == 192 && (second == 168 || (second == 0 && (third == 0 || third == 2)))) &&
                !(first == 198 && (second == 18 || second == 19 || (second == 51 && third == 100))) &&
                !(first == 203 && second == 0 && third == 113)
        }
        if info.ai_family == AF_INET6 {
            let value = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return withUnsafeBytes(of: value) { bytes in
                (bytes[0] & 0xe0) == 0x20 && !(bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8)
            }
        }
        return false
    }
}

struct JamfConnection: Sendable {
    let baseURL: URL
    let clientID: String
    let tokenPath: String
    let downloadPolicy: DownloadPolicy

    init(baseURL: URL, clientID: String, tokenPath: String, allowedHosts: [String], fixture: Bool) throws {
        guard clientID.utf8.count <= 512,
              !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ["/api/v1/oauth/token", "/api/oauth/token"].contains(tokenPath),
              baseURL.path.isEmpty || baseURL.path == "/",
              baseURL.query == nil else { throw JamfAPIError.invalidConfiguration }
        let hosts = Set(allowedHosts.map { $0.lowercased() })
        if fixture {
            guard hosts == ["127.0.0.1"], DownloadPolicy.loopback.allows(baseURL) else {
                throw JamfAPIError.invalidConfiguration
            }
            downloadPolicy = .loopback
        } else {
            guard !hosts.isEmpty, hosts.allSatisfy(Self.isDNSName), let host = baseURL.host?.lowercased(),
                  Self.isDNSName(host), DownloadPolicy.https([host]).allows(baseURL) else {
                throw JamfAPIError.invalidConfiguration
            }
            downloadPolicy = .https(hosts)
        }
        self.baseURL = baseURL
        self.clientID = clientID
        self.tokenPath = tokenPath
    }

    static func isDNSName(_ value: String) -> Bool {
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard value.utf8.count <= 253, labels.count >= 2,
              labels.last?.utf8.first.map({ (97...122).contains($0) }) == true else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }
}

struct JamfCacheConfig: Sendable {
    let cacheRoot: String
    let listenAddress: String
    let listenPort: Int
    let tls: GatewayTLS?
    let allowedPackageNames: Set<String>?
    let cachePolicy: CachePolicy
    let connection: JamfConnection
    var gatewayHostname: String? = nil
    var helperSocketPath: String? = nil
    var upstreamRetryAttempts = 0
    var healthPath = "/health"
    var readyPath = "/ready"
    var metricsPath = "/metrics"
    var logDetailMode = "minimal"
    var logRetentionDays = 14

    private struct Input: Decodable {
        let cacheRoot: String
        let listenAddress: String?
        let listenPort: Int?
        let tls: GatewayTLS?
        let allowedPackageNames: [String]?
        let cachePolicy: CachePolicy?
        let jamfBaseURL: URL
        let jamfClientID: String
        let jamfTokenPath: String?
        let allowedDownloadHosts: [String]
    }

    static func load(path: String, fixture: Bool) throws -> Self {
        guard path.hasPrefix("/"), !path.utf8.contains(0), fixture == (geteuid() != 0) else {
            throw JamfAPIError.invalidConfiguration
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw JamfAPIError.invalidConfiguration }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0, info.st_size <= 65_536,
              let data = try? file.read(upToCount: 65_537), data.count <= 65_536,
              let input = try? JSONDecoder().decode(Input.self, from: data),
              input.cacheRoot.hasPrefix("/"), !input.cacheRoot.utf8.contains(0),
              ((fixture ? 0 : 1)...65_535).contains(input.listenPort ?? 8443),
              !(input.listenAddress ?? "").utf8.contains(0),
              input.allowedPackageNames.map({ !$0.isEmpty && $0.allSatisfy(PackagePath.isValidFilename) }) ?? true
        else { throw JamfAPIError.invalidConfiguration }
        let connection = try JamfConnection(baseURL: input.jamfBaseURL, clientID: input.jamfClientID,
                                            tokenPath: input.jamfTokenPath ?? "/api/v1/oauth/token",
                                            allowedHosts: input.allowedDownloadHosts, fixture: fixture)
        return Self(cacheRoot: input.cacheRoot, listenAddress: input.listenAddress ?? "127.0.0.1",
                    listenPort: input.listenPort ?? 8443, tls: input.tls,
                    allowedPackageNames: input.allowedPackageNames.map { Set($0) },
                    cachePolicy: input.cachePolicy ?? .standard, connection: connection)
    }
}

extension JamfCacheConfig {
    // Reuse the runtime's validation for preference candidates and one-time imports.
    static func preferences(_ values: [String: CacheSettingValue]) throws -> Self {
        func string(_ key: CacheSetting) -> String? { values[key.rawValue]?.string }
        func number(_ key: CacheSetting) -> Int64? { values[key.rawValue]?.integer }
        func strings(_ key: CacheSetting) -> [String]? { values[key.rawValue]?.strings }

        guard let root = string(.cacheRoot), Self.validRoot(root),
              let address = string(.listenAddress), Self.isIPAddress(address),
              let port = number(.listenPort), (1...65_535).contains(port),
              let minimum = number(.minimumFreeBytes), minimum >= 0,
              number(.maximumCacheBytes).map({ $0 > 0 }) ?? true,
              let fills = number(.maxConcurrentFills), (1...256).contains(fills),
              let timeout = number(.fillQueueTimeoutSeconds), (1...300).contains(timeout),
              let queue = number(.fillQueueMaxLength), queue >= 0, queue <= Int64(Int.max),
              let retries = number(.upstreamRetryAttempts), (0...12).contains(retries),
              let logMode = string(.logDetailMode), ["minimal", "detailed"].contains(logMode),
              let logDays = number(.logRetentionDays), (1...3650).contains(logDays),
              MetricsInventoryPolicy(values: values) != nil, ObservabilityPolicy.isValid(values)
        else { throw CacheSettingsError.invalidValue }
        let packages = strings(.allowedPackageNames)
        if let packages, packages.isEmpty || packages.count > 1_024 || !packages.allSatisfy(PackagePath.isValidFilename) {
            throw CacheSettingsError.invalidValue
        }
        let fingerprint = string(.tlsCertificateSHA256)
        if let fingerprint, !Self.isFingerprint(fingerprint) { throw CacheSettingsError.invalidValue }
        let bundle = string(.tlsCertificateBundlePEMBase64)
        let hostname = string(.gatewayHostname)?.lowercased()
        if let hostname, !JamfConnection.isDNSName(hostname) { throw CacheSettingsError.invalidValue }
        let sans = gatewayDNSNames(values)
        guard sans.count <= 100, sans.allSatisfy({ $0 == "localhost" || JamfConnection.isDNSName($0) })
        else { throw CacheSettingsError.invalidValue }

        let connection = try preferenceConnection(values)
        let policy = CachePolicy(minimumFreeBytes: minimum, maximumCacheBytes: number(.maximumCacheBytes),
                                 maxConcurrentFills: Int(fills), fillQueueTimeoutSeconds: Int(timeout),
                                 fillQueueMaxLength: Int(queue))
        let tls = fingerprint != nil || bundle != nil
            ? GatewayTLS(certificateSHA256: fingerprint, certificateBundlePEMBase64: bundle, requiredDNSNames: sans) : nil
        return Self(cacheRoot: root, listenAddress: address, listenPort: Int(port), tls: tls,
                    allowedPackageNames: packages.map(Set.init), cachePolicy: policy, connection: connection,
                    gatewayHostname: hostname, upstreamRetryAttempts: Int(retries),
                    logDetailMode: logMode, logRetentionDays: Int(logDays))
    }

    static func preferenceConnection(_ values: [String: CacheSettingValue]) throws -> JamfConnection {
        guard let base = values[CacheSetting.jamfBaseURL.rawValue]?.string.flatMap(URL.init(string:)),
              let id = values[CacheSetting.jamfClientID.rawValue]?.string,
              let token = values[CacheSetting.jamfTokenPath.rawValue]?.string,
              let hosts = values[CacheSetting.allowedDownloadHosts.rawValue]?.strings, hosts.count <= 256
        else { throw CacheSettingsError.invalidValue }
        return try JamfConnection(baseURL: base, clientID: id, tokenPath: token, allowedHosts: hosts, fixture: false)
    }

    static func gatewayDNSNames(_ values: [String: CacheSettingValue]) -> [String] {
        let extra = values[CacheSetting.tlsSANs.rawValue]?.strings ?? []
        let hostname = values[CacheSetting.gatewayHostname.rawValue]?.string
        return Set((extra + [hostname].compactMap { $0 }).map { $0.lowercased() }).sorted()
    }

    var preferenceValues: [String: CacheSettingValue] {
        var values: [CacheSetting: CacheSettingValue] = [
            .cacheRoot: .string(cacheRoot), .listenAddress: .string(listenAddress), .listenPort: .integer(Int64(listenPort)),
            .jamfBaseURL: .string(connection.baseURL.absoluteString), .jamfClientID: .string(connection.clientID),
            .jamfTokenPath: .string(connection.tokenPath), .minimumFreeBytes: .integer(cachePolicy.minimumFreeBytes),
            .maxConcurrentFills: .integer(Int64(cachePolicy.maxConcurrentFills)),
            .fillQueueTimeoutSeconds: .integer(Int64(cachePolicy.fillQueueTimeoutSeconds)),
            .fillQueueMaxLength: .integer(Int64(cachePolicy.fillQueueMaxLength))
        ]
        if case .https(let hosts) = connection.downloadPolicy { values[.allowedDownloadHosts] = .strings(hosts.sorted()) }
        values[.maximumCacheBytes] = cachePolicy.maximumCacheBytes.map(CacheSettingValue.integer)
        values[.allowedPackageNames] = allowedPackageNames.map { .strings($0.sorted()) }
        values[.tlsCertificateSHA256] = tls?.certificateSHA256.map(CacheSettingValue.string)
        values[.tlsCertificateBundlePEMBase64] = tls?.certificateBundlePEMBase64.map(CacheSettingValue.string)
        return Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) })
    }

    private static func validRoot(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return path.utf8.count <= 1_024 && !path.utf8.contains(0) && parts.count >= 3
            && parts.first == "" && parts.dropFirst().allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func isIPAddress(_ address: String) -> Bool {
        guard !address.utf8.contains(0) else { return false }
        var v4 = in_addr()
        var v6 = in6_addr()
        return address.withCString { inet_pton(AF_INET, $0, &v4) == 1 || inet_pton(AF_INET6, $0, &v6) == 1 }
    }

    private static func isFingerprint(_ fingerprint: String) -> Bool {
        fingerprint.utf8.count == 64 && fingerprint.lowercased().utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

}
