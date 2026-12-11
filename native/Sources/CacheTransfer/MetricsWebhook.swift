import CryptoKit
import Darwin
import Foundation
import Network
import NIOCore
import NIOHTTP1
import NIOTransportServices
import OSLog
import PlatformIPC
import Security
import Synchronization

struct MetricsWebhookPolicy: Equatable, Sendable {
    static let preferenceKeys = Set([
        CacheSetting.metricsSnapshotIntervalSeconds, .metricsWebhookEnabled, .metricsWebhookAllowedHosts,
        .metricsWebhookAllowPrivateIPs, .metricsWebhookAuthMode, .metricsWebhookHMACSecretFile,
        .metricsWebhookMaxAttempts, .metricsWebhookTimeoutSeconds,
    ].map(\.rawValue))

    struct Destination: Equatable, Sendable {
        let url: URL
        let allowPrivateIPs: Bool
        let secretFile: String?
        let attempts: Int
        let timeout: Int
    }

    static let standard = Self(interval: 60, destination: nil)
    let interval: Int
    let destination: Destination?

    static func isValid(_ values: [String: CacheSettingValue]) -> Bool {
        Self(values: values, url: nil) != nil
    }

    static func endpoint(_ raw: String) -> URL? {
        guard (1...CacheSettingsChange.maximumWebhookURLBytes).contains(raw.utf8.count),
              !raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) ||
                  CharacterSet.controlCharacters.contains($0) }),
              let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              let host = parts.host.map(normalizedHost), validHost(host),
              (1...65_535).contains(parts.port ?? 443) else { return nil }
        return parts.url
    }

    init(interval: Int, destination: Destination?) {
        self.interval = interval
        self.destination = destination
    }

    init?(values: [String: CacheSettingValue], url: URL?) {
        func value(_ key: CacheSetting) -> CacheSettingValue? { values[key.rawValue] ?? key.defaultValue }
        let hosts = Set((value(.metricsWebhookAllowedHosts)?.strings ?? []).map(Self.normalizedHost))
        let secretFile = value(.metricsWebhookHMACSecretFile)?.string
        guard let interval = value(.metricsSnapshotIntervalSeconds)?.integer, (10...86_400).contains(interval),
              let attempts = value(.metricsWebhookMaxAttempts)?.integer, (1...5).contains(attempts),
              let timeout = value(.metricsWebhookTimeoutSeconds)?.integer, (1...300).contains(timeout),
              let auth = value(.metricsWebhookAuthMode)?.string, ["none", "hmac"].contains(auth),
              hosts.allSatisfy(Self.validHost),
              secretFile.map({ $0.hasPrefix("/") && !$0.utf8.contains(0) }) ?? true else { return nil }
        self.interval = Int(interval)
        if value(.metricsWebhookEnabled)?.boolean == true,
           let url, let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host,
           hosts.contains(Self.normalizedHost(host)), auth == "none" || secretFile != nil {
            destination = Destination(url: url, allowPrivateIPs: value(.metricsWebhookAllowPrivateIPs)?.boolean == true,
                                      secretFile: auth == "hmac" ? secretFile : nil, attempts: Int(attempts), timeout: Int(timeout))
        } else {
            destination = nil
        }
    }

    static func normalizedHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        return host
    }

    private static func validHost(_ host: String) -> Bool {
        JamfConnection.isDNSName(host) ||
            host == "localhost" ||
            (try? SocketAddress(ipAddress: host, port: 443)) != nil
    }

    static func readProtectedFile(_ path: String, maximum: Int, allowGroupRead: Bool) throws -> Data {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw WebhookError.authentication }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o037 == 0, info.st_size <= maximum,
              info.st_mode & 0o040 == 0 || (allowGroupRead && info.st_gid == getegid()),
              let data = try file.read(upToCount: maximum + 1), data.count <= maximum else {
            throw WebhookError.authentication
        }
        return data
    }
}

private enum WebhookError: Error {
    case destination, authentication, response, timeout
}

final class MetricsWebhook: Sendable {
    typealias Send = @Sendable (MetricsWebhookPolicy.Destination, HTTPHeaders, Data, @escaping @Sendable () -> Bool) async throws -> Void

    private struct Result {
        var destination: MetricsWebhookPolicy.Destination?
        var succeeded = false
        var failures = 0
    }

    struct Delivery: Sendable {
        let destination: MetricsWebhookPolicy.Destination
        let report: GatewayMetrics.Report
    }

    private let result = Mutex(Result())
    private let logger = Logger(subsystem: "ch.appfruit.jcds-cache.platform", category: "webhook")
    private let send: Send

    init(send: @escaping Send = WebhookTransport.post) {
        self.send = send
    }

    func status(for destination: MetricsWebhookPolicy.Destination?) -> MetricsSnapshot.Reporter {
        result.withLock { state in
            if state.destination != destination { state = Result(destination: destination) }
            return .init(webhookEnabled: destination != nil, previousDeliverySucceeded: state.succeeded,
                         consecutiveFailures: state.failures)
        }
    }

    func deliver(_ delivery: Delivery, isCurrent: @escaping @Sendable () -> Bool) async {
        let destination = delivery.destination
        do {
            let secret = try destination.secretFile.map { path in
                let bytes = try MetricsWebhookPolicy.readProtectedFile(path, maximum: 65_536, allowGroupRead: true)
                let isWhitespace: (UInt8) -> Bool = { $0 == 32 || (9...13).contains($0) }
                let leading = bytes.drop(while: isWhitespace)
                let trimmed = leading.reversed().drop(while: isWhitespace).reversed()
                guard trimmed.count >= 32 else { throw WebhookError.authentication }
                return Data(trimmed)
            }
            for attempt in 0..<destination.attempts {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(250 * (1 << (attempt - 1)))) }
                guard isCurrent(), !Task.isCancelled else { return }
                let headers = Self.headers(for: delivery.report, secret: secret)
                do {
                    try await send(destination, headers, delivery.report.body, isCurrent)
                    if !Task.isCancelled, isCurrent() { record(true, for: destination) }
                    return
                } catch {
                    if Task.isCancelled { return }
                }
            }
        } catch {
            if Task.isCancelled { return }
        }
        if isCurrent() { record(false, for: destination) }
    }

    static func headers(for report: GatewayMetrics.Report, secret: Data?, now: Date = .now) -> HTTPHeaders {
        var headers: HTTPHeaders = ["Content-Type": "application/json", "X-JCDS-Event-ID": report.eventID]
        if let secret {
            let timestamp = String(Int64(now.timeIntervalSince1970))
            var data = Data((timestamp + "\n").utf8)
            data.append(report.body)
            let digest = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: secret))
            headers.add(name: "X-JCDS-Timestamp", value: timestamp)
            headers.add(name: "X-JCDS-Signature", value: "sha256=" + digest.map { String(format: "%02x", $0) }.joined())
        }
        return headers
    }

    private func record(_ success: Bool, for destination: MetricsWebhookPolicy.Destination) {
        let failures = result.withLock { state -> Int in
            guard state.destination == destination else { return 0 }
            state.succeeded = success
            state.failures = success ? 0 : state.failures + 1
            return state.failures
        }
        if failures == 1 || (failures > 1 && failures.isMultiple(of: 10)) {
            logger.warning("Metrics webhook delivery failed (\(failures, privacy: .public) consecutive failures)")
        }
    }
}

enum WebhookTransport {
    private static let group = NIOTSEventLoopGroup(loopCount: 1)
    private static let trustQueue = DispatchQueue(label: "ch.appfruit.jcds-cache.webhook-trust")
    private static let dnsQueue = DispatchQueue(label: "ch.appfruit.jcds-cache.webhook-dns")

    static func post(_ destination: MetricsWebhookPolicy.Destination, headers: HTTPHeaders, body: Data,
                     isCurrent: @escaping @Sendable () -> Bool) async throws {
        try await post(destination, headers: headers, body: body, isCurrent: isCurrent, trustAnchors: [])
    }

    static func post(_ destination: MetricsWebhookPolicy.Destination, headers: HTTPHeaders, body: Data,
                     isCurrent: @escaping @Sendable () -> Bool, trustAnchors: [Data]) async throws {
        guard let parts = URLComponents(url: destination.url, resolvingAgainstBaseURL: false),
              let originalHost = parts.host else { throw WebhookError.destination }
        let hostname = MetricsWebhookPolicy.normalizedHost(originalHost)
        let port = parts.port ?? 443
        let deadline = ContinuousClock.now + .seconds(destination.timeout)
        let address = try await dnsQueue.asyncResult {
            try resolve(hostname, port: port, allowPrivateIPs: destination.allowPrivateIPs)
        }
        try Task.checkCancellation()
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw WebhookError.timeout }

        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        if (try? SocketAddress(ipAddress: hostname, port: port)) == nil {
            sec_protocol_options_set_tls_server_name(options, hostname)
        }
        sec_protocol_options_set_verify_block(options, { _, peer, complete in
            let trust = sec_trust_copy_ref(peer).takeRetainedValue()
            let policy = SecPolicyCreateSSL(true, hostname as CFString)
            guard SecTrustSetPolicies(trust, policy) == errSecSuccess else { complete(false); return }
            if !trustAnchors.isEmpty {
                let roots = trustAnchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
                guard roots.count == trustAnchors.count, SecTrustSetAnchorCertificates(trust, roots as CFArray) == errSecSuccess,
                      SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else {
                    complete(false)
                    return
                }
            }
            complete(SecTrustEvaluateWithError(trust, nil))
        }, trustQueue)

        guard let numericHost = address.ipAddress else { throw WebhookError.destination }
        let channel = try await NIOTSConnectionBootstrap(group: group)
            .tlsOptions(tls)
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            .connectTimeout(.nanoseconds(remaining.components.seconds * 1_000_000_000 + remaining.components.attoseconds / 1_000_000_000))
            .connect(host: numericHost, port: port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    return try NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>(wrappingChannelSynchronously: channel)
                }
            }

        var requestHeaders = headers
        requestHeaders.add(name: "Host", value: originalHost + (port == 443 ? "" : ":\(port)"))
        requestHeaders.add(name: "Content-Length", value: String(body.count))
        requestHeaders.add(name: "Connection", value: "close")
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        let target = path + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: target, headers: requestHeaders)
        try await withTaskCancellationHandler {
            guard isCurrent(), !Task.isCancelled else {
                channel.channel.close(promise: nil)
                throw CancellationError()
            }
            try await withThrowingTaskGroup(of: Void.self) { tasks in
                tasks.addTask {
                    try await channel.executeThenClose { inbound, outbound in
                        let buffer = ByteBuffer(bytes: body)
                        try await outbound.write(contentsOf: [.head(head), .body(.byteBuffer(buffer)), .end(nil)])
                        for try await part in inbound {
                            if case .head(let reply) = part, reply.status.code >= 200 {
                                guard reply.status.code < 300 else { throw WebhookError.response }
                                return
                            }
                        }
                        throw WebhookError.response
                    }
                }
                tasks.addTask {
                    try await ContinuousClock().sleep(until: deadline)
                    channel.channel.close(promise: nil)
                    throw WebhookError.timeout
                }
                defer { tasks.cancelAll() }
                try await tasks.next()
            }
        } onCancel: {
            channel.channel.close(promise: nil)
        }
    }

    static func resolve(_ host: String, port: Int, allowPrivateIPs: Bool) throws -> SocketAddress {
        var info: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_NUMERICSERV
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let info else { throw WebhookError.destination }
        defer { freeaddrinfo(info) }
        var selected: SocketAddress?
        var node: UnsafeMutablePointer<addrinfo>? = info
        while let address = node {
            let value = address.pointee
            guard allowPrivateIPs || DownloadPolicy.isPublic(value) else { throw WebhookError.destination }
            if selected == nil, let ip = value.ai_addr {
                switch value.ai_family {
                case AF_INET:
                    selected = ip.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { SocketAddress($0.pointee) }
                case AF_INET6:
                    selected = ip.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { SocketAddress($0.pointee) }
                default: break
                }
            }
            node = value.ai_next
        }
        guard let selected else { throw WebhookError.destination }
        return selected
    }
}

private extension DispatchQueue {
    func asyncResult<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            async { continuation.resume(with: Result(catching: operation)) }
        }
    }
}
