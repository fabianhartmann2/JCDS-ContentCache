import Darwin
import Foundation
import Network
import NIOCore
import NIOHTTP1
import PlatformIPC
import Synchronization

public final class CacheStatusMonitor: Sendable {
    private let status = Mutex<CacheOperationalStatus?>(nil)
    private let certificate = Mutex<TLSIdentityStatus.Certificate?>(nil)
    private let desiredTLS = Mutex<TLSIdentityStatus?>(nil)
    private let availability = Mutex<GatewayAvailability?>(nil)
    private let packageActivity = Mutex<JamfPackageActivity?>(nil)

    public var jamfPackageActivity: JamfPackageActivity? { packageActivity.withLock { $0 } }

    fileprivate func recordPackageActivity(_ activity: JamfPackageActivity) {
        packageActivity.withLock { $0 = activity }
    }

    public var tlsIdentity: TLSIdentityStatus? {
        let draft = desiredTLS.withLock { $0 }
        let active = certificate.withLock { $0 }
        guard draft != nil || active != nil else { return nil }
        return TLSIdentityStatus(certificate: active, request: draft?.request,
                                 isServing: snapshot?.tls == true && (active?.validUntil ?? .distantPast) > .now,
                                 activeHostname: draft?.activeHostname, desiredHostname: draft?.desiredHostname,
                                 change: draft?.change, missingDNSNames: draft?.missingDNSNames)
    }

    public var gatewayAvailability: GatewayAvailability? { availability.withLock { $0 } }

    public func setGatewayAvailability(_ value: GatewayAvailability?) {
        availability.withLock { $0 = value }
        if value == .paused || value == .expired { record(nil) }
    }

    fileprivate func recordCertificate(_ value: TLSIdentityStatus.Certificate) {
        certificate.withLock { $0 = value }
    }

    fileprivate func recordDraft(_ info: TLSIdentityStatus) {
        desiredTLS.withLock { current in
            if current?.desiredHostname == info.desiredHostname,
               let previous = current?.request, let request = info.request,
               previous.dnsNames == request.dnsNames, previous.createdAt > request.createdAt {
                current = TLSIdentityStatus(certificate: nil, request: previous, isServing: false,
                                            activeHostname: info.activeHostname, desiredHostname: info.desiredHostname,
                                            change: info.change, missingDNSNames: info.missingDNSNames)
            } else {
                current = info
            }
        }
    }

    public init() {}

    public var snapshot: CacheOperationalStatus? { status.withLock { $0 } }

    fileprivate func record(_ snapshot: CacheOperationalStatus?) {
        status.withLock { $0 = snapshot }
    }
}

public enum CacheRuntime {
    public static func validateJamf(
        _ service: Service, configPath: String, readSecret: (String) throws -> String
    ) throws {
        let config = try JamfCacheConfig.load(path: configPath, fixture: false)
        _ = try CacheStore(root: config.cacheRoot)
        switch service {
        case .helper: _ = try readSecret(config.connection.clientID)
        case .gateway:
            _ = try SocketAddress(ipAddress: config.listenAddress, port: config.listenPort)
            guard let tls = config.tls else { throw GatewayTLSError.configuration }
            _ = try tls.options()
        }
    }

    public static func runFixture(_ service: Service, manifestPath: String, testKeychainPath: String? = nil,
                                  authorizeDownload: PackageDownloadAuthorization? = nil) async throws {
        let manifest = try CacheManifest.load(path: manifestPath)
        let objects = Dictionary(uniqueKeysWithValues: manifest.packages.map { ($0.spec.name, $0) })
        let tls: NWProtocolTLS.Options?
        let certificate: TLSIdentityStatus.Certificate?
        if service == .gateway, manifest.tls != nil || testKeychainPath != nil {
            guard let config = manifest.tls, let testKeychainPath else { throw GatewayTLSError.configuration }
            let resolved = try config.resolve(keychainPath: testKeychainPath)
            tls = resolved.options
            certificate = try GatewayTLS.metadata(resolved.certificate, source: .local)
        } else {
            tls = nil
            certificate = nil
        }
        let observations = try ProcessInfo.processInfo.environment["JCDS_FIXTURE_OBSERVATIONS"]
            .map { try ObservabilityStore(directory: $0) }
        try await run(service, root: manifest.cacheRoot, port: manifest.listenPort, catalog: objects.mapValues(\.spec),
                      policy: manifest.cachePolicy ?? .standard, tls: tls,
                      monitor: observations.map { _ in CacheStatusMonitor() }, certificate: certificate,
                      observations: observations, authorizeDownload: authorizeDownload, fixtureChartProbe: observations != nil) {
            objects[$0]
        }
    }

    public static func runJamf(
        _ service: Service, configPath: String, fixture: Bool = false, monitor: CacheStatusMonitor? = nil,
        readSecret: @escaping @Sendable (String) throws -> String
    ) async throws {
        let config = try JamfCacheConfig.load(path: configPath, fixture: fixture)
        try await runJamf(service, config: config, fixture: fixture, monitor: monitor, readSecret: readSecret)
    }

    public static func gatewayCSR(candidate: CachePreferences.TLSCandidate, regenerate: Bool = false) throws -> TLSIdentityStatus.Request {
        guard !candidate.namesAreInvalid else { throw GatewayTLSError.subjectAlternativeName }
        return try LocalTLSIdentity().request(hostname: candidate.values[CacheSetting.gatewayHostname.rawValue]?.string,
                                              dns: JamfCacheConfig.gatewayDNSNames(candidate.values),
                                              regenerate: regenerate)
    }

    public static func prepareGatewayTLS(candidate: CachePreferences.TLSCandidate, monitor: CacheStatusMonitor) -> Bool {
        let hostname = candidate.values[CacheSetting.gatewayHostname.rawValue]?.string
        let dns = JamfCacheConfig.gatewayDNSNames(candidate.values)
        let request = try? gatewayCSR(candidate: candidate)
        var change: TLSIdentityStatus.Change?
        var missing: [String]?
        if candidate.namesAreInvalid || dns.count > 100 || !dns.allSatisfy({ $0 == "localhost" || JamfConnection.isDNSName($0) }) {
            change = .invalidNames
        } else if candidate.requiresPreflight {
            let options = GatewayTLS(certificateSHA256: candidate.values[CacheSetting.tlsCertificateSHA256.rawValue]?.string,
                                     certificateBundlePEMBase64: candidate.values[CacheSetting.tlsCertificateBundlePEMBase64.rawValue]?.string,
                                     requiredDNSNames: dns)
            do {
                if options.certificateSHA256 != nil || options.certificateBundlePEMBase64 != nil {
                    let key = options.certificateSHA256 == nil ? try LocalTLSIdentity().publicKey() : nil
                    _ = try options.resolve(requestKey: key)
                } else if request == nil {
                    change = .requestUnavailable
                }
            } catch GatewayTLSError.missingDNSNames(let names) {
                change = .awaitingCertificate
                missing = names
            } catch {
                change = .invalidCertificate
            }
        }
        monitor.recordDraft(TLSIdentityStatus(certificate: nil, request: request, isServing: false,
                                             activeHostname: candidate.activeHostname, desiredHostname: hostname,
                                             change: change ?? (request == nil ? .requestUnavailable : nil),
                                             missingDNSNames: missing))
        return change == nil
    }

    public static func runManaged(
        _ service: Service, revision: CachePreferences.Revision, preferences: CachePreferences,
        monitor: CacheStatusMonitor?, observations: ObservabilityStore? = nil,
        listenerControl: GatewayListenerControl? = nil, authorizeDownload: PackageDownloadAuthorization? = nil,
        onReady: @escaping @Sendable () -> Void = {}, readSecret: @escaping @Sendable (String) throws -> String
    ) async throws {
        var config = try JamfCacheConfig.preferences(revision.values)
        config.helperSocketPath = preferences.supportDirectory + "/cache-fill.sock"
        if service == .helper, !preferences.canServe(revision.id) {
            _ = try readSecret(config.connection.clientID)
        }
        if let previousRoot = try preferences.cacheMigrationSource(for: revision.id) {
            if service == .helper {
                try await migrateCache(from: previousRoot, to: config.cacheRoot, preferences: preferences, revision: revision.id)
            } else {
                while try !preferences.helperReadyForCacheMigration(revision.id) {
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
        }
        let resolved: GatewayTLS.Resolution?
        let certificate: TLSIdentityStatus.Certificate?
        if service == .gateway {
            let local = LocalTLSIdentity()
            let configured = config.tls
            let options: GatewayTLS
            if let configured {
                options = configured
            } else {
                let bootstrap = try local.bootstrap(hostname: config.gatewayHostname,
                                                    dns: JamfCacheConfig.gatewayDNSNames(revision.values),
                                                    address: config.listenAddress)
                options = GatewayTLS(certificateSHA256: GatewayTLS.hash(bootstrap), certificateBundlePEMBase64: nil)
            }
            if configured != nil, let expiration = revision.tlsValidUntil, expiration <= .now {
                monitor?.setGatewayAvailability(.expired)
                throw GatewayTLSError.validity
            }
            let key = options.certificateSHA256 == nil ? try local.publicKey() : nil
            let resolution: GatewayTLS.Resolution
            do {
                resolution = try options.resolve(requestKey: key)
            } catch GatewayTLSError.validity {
                monitor?.setGatewayAvailability(.expired)
                throw GatewayTLSError.validity
            }
            let source: TLSIdentityStatus.Certificate.Source = configured == nil ? .bootstrap : preferences.tlsSource(of: revision)
            let info = try GatewayTLS.metadata(resolution.certificate, source: source)
            monitor?.recordCertificate(info)
            resolved = resolution
            certificate = info
        } else {
            resolved = nil
            certificate = nil
        }
        try await runJamf(service, config: config, fixture: false, monitor: monitor, preparedTLS: resolved?.options,
                          preparedCertificate: certificate, listenerControl: listenerControl, metricsDirectory: preferences.supportDirectory,
                          observations: observations, readObservability: { preferences.observabilityPolicy(revision.id) },
                          authorizeDownload: authorizeDownload,
                          liveFillLimit: { preferences.effectiveFillLimit(revision.id) },
                          readInventoryPolicy: { preferences.effectiveMetricsInventory(revision.id) },
                          readWebhookPolicy: { preferences.effectiveMetricsWebhook(revision.id) },
                          isActive: { preferences.canServe(revision.id) },
                          ready: {
                              try preferences.ready(service, revision: revision.id, tlsValidUntil: certificate?.validUntil)
                              onReady()
                          },
                          log: RuntimeLog(directory: preferences.supportDirectory + "/diagnostics", service: service,
                                          detailed: config.logDetailMode == "detailed", retentionDays: config.logRetentionDays),
                          readSecret: readSecret)
    }

    public static func cachedPackage(named name: String, preferences: CachePreferences) throws -> CachedPackageDetails? {
        try preferences.withActiveCacheRoot { try CacheStore(root: $0).cachedPackageDetails(named: name) }
    }

    public static func removeCachedPackage(_ identity: CachedPackageIdentity, preferences: CachePreferences) throws -> Int64 {
        try preferences.withActiveCacheRoot { try CacheStore(root: $0).removeCachedPackage(identity) }
    }

    public static func repairCacheFolder(preferences: CachePreferences) throws {
        guard let revision = try preferences.selectedRevision(),
              let root = revision.values[CacheSetting.cacheRoot.rawValue]?.string else {
            throw CacheSettingsError.folderRepair
        }
        let source = try preferences.cacheMigrationSource(for: revision.id)
        for directory in [source, root].compactMap({ $0 }) {
            var repaired = Set<String>()
            while true {
                do {
                    _ = try CacheStore(root: directory)
                    break
                } catch let issue as CacheFolderIssue {
                    guard issue.repairable, repaired.insert(issue.path).inserted else { throw CacheSettingsError.folderRepair }
                    try CacheDirectoryPermissions.repair(issue.path, cacheRoot: directory)
                }
            }
        }
    }

    private static func migrateCache(from previousRoot: String, to root: String,
                                     preferences: CachePreferences, revision: UUID) async throws {
        let previous = try CacheStore(root: previousRoot)
        let lock: Int32
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            if let acquired = try? previous.lockHelper() { lock = acquired; break }
            guard ContinuousClock.now < deadline else { throw CacheSettingsError.activation }
            try await Task.sleep(for: .milliseconds(100))
        }
        defer { close(lock) }
        let destination = try CacheStore(root: root)
        try destination.migratePublishedFiles(from: previous) {
            try Task.checkCancellation()
            guard try preferences.selectedRevision()?.id == revision else { throw CacheSettingsError.activation }
        }
    }

    public static func testJamfAuthentication(
        values: [String: CacheSettingValue], readSecret: @escaping @Sendable (String) throws -> String
    ) async -> JamfAuthenticationResult {
        guard let connection = try? JamfCacheConfig.preferenceConnection(values) else { return .configuration }
        let client = JamfClient(config: connection) { try readSecret(connection.clientID) }
        do {
            try await client.verifyAuthentication()
            return .authenticated
        } catch JamfAPIError.credentials { return .credentials }
        catch JamfAPIError.timeout { return .timeout }
        catch JamfAPIError.invalidResponse { return .invalidResponse }
        catch { return .unavailable }
    }

    public static func inspectJamfDistributionPoints(
        _ settings: JamfDistributionPointSettings, readSecret: @escaping @Sendable (String) throws -> String
    ) async -> JamfDistributionPointReport {
        guard let connection = try? JamfCacheConfig.preferenceConnection(settings.revision.values) else {
            return JamfDistributionPointReport(problem: .configuration)
        }
        let client = JamfClient(config: connection) { try readSecret(connection.clientID) }
        let inspector = JamfDistributionPointInspection(read: client.readDistributionPointJSON)
        do {
            return try await withThrowingTaskGroup(of: JamfDistributionPointReport.self) { group in
                group.addTask { try await inspector.inspect(settings.target) }
                group.addTask {
                    try await Task.sleep(for: .seconds(45))
                    throw JamfDistributionPointReport.Problem.timeout
                }
                defer { group.cancelAll() }
                guard let report = try await group.next() else { throw JamfDistributionPointReport.Problem.invalidResponse }
                return report
            }
        } catch {
            return JamfDistributionPointReport(problem: JamfDistributionPointInspection.problem(for: error))
        }
    }

    private static func runJamf(
        _ service: Service, config: JamfCacheConfig, fixture: Bool, monitor: CacheStatusMonitor?,
        preparedTLS: NWProtocolTLS.Options? = nil, preparedCertificate: TLSIdentityStatus.Certificate? = nil,
        listenerControl: GatewayListenerControl? = nil, metricsDirectory: String? = nil, observations: ObservabilityStore? = nil,
        readObservability: @escaping @Sendable () -> ObservabilityPolicy = { .standard },
        authorizeDownload: PackageDownloadAuthorization? = nil,
        liveFillLimit: (@Sendable () -> Int?)? = nil,
        readInventoryPolicy: @escaping @Sendable () -> MetricsInventoryPolicy? = { .standard },
        readWebhookPolicy: @escaping @Sendable () -> MetricsWebhookPolicy? = { .standard },
        isActive: @escaping @Sendable () -> Bool = { true },
        ready: @escaping @Sendable () throws -> Void = {}, log: RuntimeLog? = nil,
        readSecret: @escaping @Sendable (String) throws -> String
    ) async throws {
        if service == .helper {
            let jamf = JamfClient(config: config.connection, retryAttempts: config.upstreamRetryAttempts,
                                  observePackageRequest: { monitor?.recordPackageActivity($0) }) {
                try readSecret(config.connection.clientID)
            }
            try await run(service, root: config.cacheRoot, port: config.listenPort, catalog: nil,
                          allowedPackages: config.allowedPackageNames, policy: config.cachePolicy,
                          helperSocketPath: config.helperSocketPath, liveFillLimit: liveFillLimit, observations: observations,
                          isActive: isActive, ready: ready, log: log, resolve: jamf.resolve)
        } else {
            let tls: NWProtocolTLS.Options?
            let certificate: TLSIdentityStatus.Certificate?
            if let preparedTLS {
                tls = preparedTLS
                certificate = preparedCertificate
            } else if fixture {
                tls = nil
                certificate = nil
            } else {
                guard let settings = config.tls else { throw GatewayTLSError.configuration }
                let resolved = try settings.resolve()
                tls = resolved.options
                certificate = try GatewayTLS.metadata(resolved.certificate, source: .local)
            }
            try await run(service, root: config.cacheRoot, port: config.listenPort, catalog: nil,
                          allowedPackages: config.allowedPackageNames, policy: config.cachePolicy,
                          listenAddress: fixture ? "127.0.0.1" : config.listenAddress, hostname: config.gatewayHostname, tls: tls, monitor: monitor,
                          certificate: certificate, listenerControl: listenerControl, metricsDirectory: metricsDirectory, helperSocketPath: config.helperSocketPath,
                          healthPath: config.healthPath, readyPath: config.readyPath, metricsPath: config.metricsPath,
                          readInventoryPolicy: readInventoryPolicy, readWebhookPolicy: readWebhookPolicy,
                          observations: observations, readObservability: readObservability,
                          authorizeDownload: authorizeDownload, isActive: isActive, ready: ready, log: log) { _ in nil }
        }
    }

    #if DEBUG
    public static func runJamfLiveSmoke(
        _ service: Service, environmentPath: String, cacheRoot: String, filename: String
    ) async throws {
        let components = cacheRoot.split(separator: "/", omittingEmptySubsequences: false)
        guard geteuid() != 0, PackagePath.isValidFilename(filename), components.count == 5,
              components[0].isEmpty, components[1] == "private", components[2] == "tmp",
              components[3].hasPrefix("jcds-live."), components[4] == "cache", !cacheRoot.utf8.contains(0)
        else { throw CacheError.invalidManifest }
        var parent = stat()
        guard lstat(String(cacheRoot.dropLast("/cache".count)), &parent) == 0,
              (parent.st_mode & S_IFMT) == S_IFDIR, parent.st_uid == geteuid(), (parent.st_mode & 0o077) == 0
        else { throw CacheError.invalidManifest }
        if service == .helper {
            let settings = try PrivateJamfEnvironment.load(path: environmentPath)
            let jamf = JamfClient(config: settings.connection, maximumDownloadBytes: 1_048_576) { settings.clientSecret }
            try await run(service, root: cacheRoot, port: 0, catalog: nil, allowedPackages: [filename], resolve: jamf.resolve)
        } else {
            try await run(service, root: cacheRoot, port: 0, catalog: nil, allowedPackages: [filename]) { _ in nil }
        }
    }
    #endif

    private static func run(
        _ service: Service, root: String, port: Int, catalog: [String: PackageSpec]?,
        allowedPackages: Set<String>? = nil, policy: CachePolicy = .standard,
        listenAddress: String = "127.0.0.1", hostname: String? = nil, tls: NWProtocolTLS.Options? = nil, monitor: CacheStatusMonitor? = nil,
        certificate: TLSIdentityStatus.Certificate? = nil, listenerControl: GatewayListenerControl? = nil, metricsDirectory: String? = nil, helperSocketPath: String? = nil,
        healthPath: String = "/health", readyPath: String = "/ready", metricsPath: String = "/metrics",
        liveFillLimit: (@Sendable () -> Int?)? = nil,
        readInventoryPolicy: @escaping @Sendable () -> MetricsInventoryPolicy? = { .standard },
        readWebhookPolicy: @escaping @Sendable () -> MetricsWebhookPolicy? = { .standard },
        observations: ObservabilityStore? = nil, readObservability: @escaping @Sendable () -> ObservabilityPolicy = { .standard },
        authorizeDownload: PackageDownloadAuthorization? = nil,
        fixtureChartProbe: Bool = false,
        isActive: @escaping @Sendable () -> Bool = { true },
        ready: @escaping @Sendable () throws -> Void = {}, log: RuntimeLog? = nil,
        resolve: @escaping PackageResolver
    ) async throws {
        let store = try CacheStore(root: root, controlSocket: helperSocketPath)
        let downloadMonitor = observations.map { store in
            Task {
                while !Task.isCancelled {
                    store.flushDownloadActivity(service: service)
                    do {
                        let remaining = 1 - Date.now.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)
                        try await Task.sleep(for: .seconds(remaining + 0.02))
                    } catch { break }
                }
            }
        }
        defer {
            downloadMonitor?.cancel()
            observations?.flushDownloadActivity(service: service, includingCurrent: true)
        }
        switch service {
        case .helper:
            let lock = try store.lockHelper()
            defer { close(lock) }
            try store.cleanAbandonedTransfers()
            let coordinator = FillCoordinator(store: store, staticCatalog: catalog, policy: policy, observations: observations, resolve: resolve)
            if let value = liveFillLimit?() { await coordinator.applyFillLimit(value) }
            let policyWatcher = liveFillLimit.map { readLimit in
                Task {
                    var nextLog = ContinuousClock.now + .seconds(3600)
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { break }
                        if let value = readLimit() { await coordinator.applyFillLimit(value) }
                        if let log, ContinuousClock.now >= nextLog {
                            log.record("listener running")
                            nextLog = .now + .seconds(3600)
                        }
                    }
                }
            }
            defer { policyWatcher?.cancel() }
            let address = try SocketAddress(unixDomainSocketPath: store.controlSocket)
            try await HTTPTransport.serve(at: address, onReady: { _ in
                guard chmod(store.controlSocket, 0o600) == 0 else { throw CacheError.invalidStore }
                try ready()
                log?.record("listener ready")
                observations?.record(ObservedEvent(kind: .service, level: .success, title: "Helper bereit"))
                announce("READY helper")
            }) { request, writer in
                guard isActive() else {
                    try await HTTPTransport.sendStatus(.serviceUnavailable, headers: ["Retry-After": "1"], to: writer)
                    return
                }
                if request.method == .GET, request.uri == "/status" {
                    try await HTTPTransport.sendJSON(coordinator.metrics(), to: writer)
                    return
                }
                guard request.method == .POST else {
                    try await HTTPTransport.sendStatus(.methodNotAllowed, headers: ["Allow": "POST"], to: writer)
                    return
                }
                guard request.uri.hasPrefix("/fills/"),
                      let filename = try? PackagePath.filename(from: "/packages/" + request.uri.dropFirst("/fills/".count))
                else {
                    try await HTTPTransport.sendStatus(.badRequest, to: writer)
                    return
                }
                if let allowedPackages, !allowedPackages.contains(filename) {
                    try await HTTPTransport.sendStatus(.notFound, to: writer)
                    return
                }
                let fill: FillResult
                do {
                    fill = try await coordinator.request(filename)
                } catch JamfAPIError.timeout {
                    try await HTTPTransport.sendStatus(.gatewayTimeout, to: writer)
                    return
                } catch is JamfAPIError {
                    try await HTTPTransport.sendStatus(.badGateway, to: writer)
                    return
                } catch {
                    try await HTTPTransport.sendStatus(.internalServerError, to: writer)
                    return
                }
                switch fill {
                case .accepted(let package, let id, let source):
                    try await HTTPTransport.sendStatus(.accepted, headers: [
                        "X-Cache-Flight": id.uuidString, "X-Package-Source": source.rawValue,
                        "X-Cache-Length": String(package.length), "X-Cache-SHA3": package.sha3,
                    ], to: writer)
                case .local(let package):
                    try await HTTPTransport.sendStatus(.ok, headers: [
                        "X-Cache-Length": String(package.length), "X-Cache-SHA3": package.sha3,
                    ], to: writer)
                case .busy: try await HTTPTransport.sendStatus(.serviceUnavailable, to: writer)
                case .insufficientStorage: try await HTTPTransport.sendStatus(.insufficientStorage, to: writer)
                case .missing: try await HTTPTransport.sendStatus(.notFound, to: writer)
                case .upstreamError: try await HTTPTransport.sendStatus(.badGateway, to: writer)
                case .upstreamTimeout: try await HTTPTransport.sendStatus(.gatewayTimeout, to: writer)
                }
            }

        case .gateway:
            guard authorizeDownload == nil || tls != nil else { throw GatewayTLSError.configuration }
            let metrics = GatewayMetrics(store: store, identityDirectory: metricsDirectory, address: listenAddress, hostname: hostname,
                                         certificate: certificate, readInventoryPolicy: readInventoryPolicy,
                                         observations: observations, readDebug: { readObservability().debug })
            let authenticationEvents = authorizeDownload.map { _ in
                DownloadAuthenticationEvents(observations: observations, readDebug: { readObservability().debug })
            }
            defer { authenticationEvents?.flush(force: true) }
            let gateway = PackageGateway(store: store, catalog: catalog, allowedPackages: allowedPackages,
                                         policy: policy, usesTLS: tls != nil,
                                         healthPath: healthPath, readyPath: readyPath, metricsPath: metricsPath, metrics: metrics,
                                         authorizeDownload: authorizeDownload, authenticationEvents: authenticationEvents)
            let listening = Mutex(false)
            let webhook = MetricsWebhook()
            let (deliveries, deliveryQueue) = AsyncStream.makeStream(of: MetricsWebhook.Delivery.self, bufferingPolicy: .bufferingNewest(1))
            let deliveryTask = Task {
                for await delivery in deliveries {
                    await webhook.deliver(delivery) {
                        isActive() && readWebhookPolicy()?.destination == delivery.destination
                            && metrics.inventoryPolicy == delivery.report.inventoryPolicy
                    }
                }
            }
            let monitorTask = Task {
                var nextLog = ContinuousClock.now
                var nextReport = ContinuousClock.now
                var sequence: UInt64 = 0
                var reportedPolicy: MetricsInventoryPolicy?
                var reportedWebhook: MetricsWebhookPolicy?
                var lastCleanup = CleanupMetrics()
                var nextServiceSample = ContinuousClock.now
                var nextExpiry = ContinuousClock.now
                var lastRetention = 0
                while !Task.isCancelled {
                    authenticationEvents?.flush()
                    if listening.withLock({ $0 }), isActive() {
                        let status = await gateway.operationalStatus(includeTraffic: monitor != nil)
                        monitor?.record(status)
                        if let observations {
                            if ContinuousClock.now >= nextServiceSample {
                                observations.record(ServiceReading(time: .now, fill: status.helper, availableBytes: status.availableBytes,
                                                                   minimumFreeBytes: status.minimumFreeBytes))
                                nextServiceSample = .now + .seconds(15)
                            }
                            let days = readObservability().retentionDays
                            if days != lastRetention || ContinuousClock.now >= nextExpiry {
                                observations.expire(retentionDays: days)
                                lastRetention = days
                                nextExpiry = .now + .seconds(60)
                            }
                        }
                        if let cleanup = status.helper?.cleanup { lastCleanup = cleanup }
                        if let policy = metrics.inventoryPolicy {
                            let webhookPolicy = readWebhookPolicy() ?? .standard
                            if policy != reportedPolicy || webhookPolicy != reportedWebhook || ContinuousClock.now >= nextReport {
                                sequence += 1
                                let destination = webhookPolicy.destination
                                let report = metrics.collect(status: status, cleanup: lastCleanup, sequence: sequence,
                                                             inventoryPolicy: policy, reporter: webhook.status(for: destination))
                                if let report, let destination {
                                    deliveryQueue.yield(.init(destination: destination, report: report))
                                }
                                reportedPolicy = policy
                                reportedWebhook = webhookPolicy
                                nextReport = .now + .seconds(webhookPolicy.interval)
                            }
                        }
                        if let log, ContinuousClock.now >= nextLog {
                            if log.detailed { log.metrics(status) }
                            else { log.record("ready=\(status.ready)") }
                            nextLog = .now + .seconds(log.detailed ? 60 : 3600)
                        }
                    }
                    do { try await Task.sleep(for: .seconds(2)) } catch { break }
                }
            }
            let networkTask = observations.map { store in
                Task {
                    var sampler = NetworkSampler()
                    while !Task.isCancelled {
                        if listening.withLock({ $0 }), isActive() {
                            sampler.ingest(InterfaceTelemetry.sample(), at: .now, tick: .now, reading: { store.record($0, sample: $1) },
                                           incident: { episode in
                                var event = ObservedEvent(id: episode.id, time: episode.started, kind: .network, level: .warning,
                                                          title: "Hohe Link-Auslastung auf " + episode.interface)
                                event.incident = episode
                                event.note = "\(episode.direction.rawValue): \(Int(episode.peak)) von \(Int(episode.capacity)) Mbit/s"
                                store.record(event)
                            })
                        }
                        do { try await Task.sleep(for: .seconds(5)) } catch { break }
                    }
                }
            }
            defer {
                monitor?.record(nil)
                monitorTask.cancel()
                networkTask?.cancel()
                deliveryTask.cancel()
                deliveryQueue.finish()
            }
            let address = try SocketAddress(ipAddress: listenAddress, port: port)
            try await HTTPTransport.serve(at: address, tls: tls, traffic: metrics.traffic, control: listenerControl, onReady: { address in
                guard let port = address.port else { throw CacheError.invalidStore }
                try ready()
                listening.withLock { $0 = true }
                log?.record("listener ready")
                observations?.record(ObservedEvent(kind: .service, level: .success, title: "Gateway bereit"))
                announce("READY gateway \(port)")
            }) { request, writer in
                guard isActive() else {
                    try await HTTPTransport.sendStatus(.serviceUnavailable, headers: ["Retry-After": "1"], to: writer)
                    return
                }
                guard (certificate?.validUntil ?? .distantFuture) > .now else { return }
                #if DEBUG
                if fixtureChartProbe, let observations, request.method == .GET, request.uri == "/fixture/live-charts" {
                    let reply = try observations.query(.init(hours: nil, liveChartOffsetSeconds: 0),
                                                       policy: .standard, cacheRoot: nil)
                    try await HTTPTransport.sendJSON(reply, to: writer)
                    return
                }
                #endif
                try await gateway.respond(to: request, with: writer)
            }
        }
    }

    private static func announce(_ line: String) {
        FileHandle.standardOutput.write(Data("\(line)\n".utf8))
    }
}

private struct PackageGateway: Sendable {
    let store: CacheStore
    let catalog: [String: PackageSpec]?
    let allowedPackages: Set<String>?
    let policy: CachePolicy
    let usesTLS: Bool
    let healthPath: String
    let readyPath: String
    let metricsPath: String
    let metrics: GatewayMetrics
    let authorizeDownload: PackageDownloadAuthorization?
    let authenticationEvents: DownloadAuthenticationEvents?

    func operationalStatus(includeTraffic: Bool = false) async -> CacheOperationalStatus {
        let helper = try? await HTTPTransport.helperMetrics(socket: store.controlSocket)
        return CacheOperationalStatus(tls: usesTLS, availableBytes: try? store.availableBytes(),
                                      minimumFreeBytes: policy.minimumFreeBytes, helper: helper,
                                      traffic: includeTraffic ? metrics.traffic.live() : nil)
    }

    func respond(to request: HTTPRequestHead, with writer: ResponseWriter) async throws {
        guard request.method == .GET || request.method == .HEAD else {
            try await HTTPTransport.sendStatus(.methodNotAllowed, headers: ["Allow": "GET, HEAD"], to: writer)
            return
        }
        let headOnly = request.method == .HEAD
        switch request.uri {
        case healthPath:
            try await HTTPTransport.sendJSON(["healthy": true], headOnly: headOnly, to: writer)
            return
        case readyPath:
            let status = await operationalStatus()
            try await HTTPTransport.sendJSON(["ready": status.ready], status: status.ready ? .ok : .serviceUnavailable,
                                             headOnly: headOnly, to: writer)
            return
        default: break
        }
        if request.uri == metricsPath || (metricsPath == "/metrics" && request.uri == "/health/metrics") {
            let headers: HTTPHeaders = ["X-Content-Type-Options": "nosniff"]
            if let report = metrics.report {
                var reportHeaders = headers
                reportHeaders.add(name: "X-JCDS-Metrics-Event-ID", value: report.eventID)
                try await HTTPTransport.sendJSONData(report.body, headOnly: headOnly, headers: reportHeaders, to: writer)
            } else {
                try await HTTPTransport.sendJSON(["status": "metrics_unavailable"], status: .serviceUnavailable,
                                                 headOnly: headOnly, headers: headers, to: writer)
            }
            return
        }
        guard let filename = try? PackagePath.filename(from: request.uri) else {
            try await HTTPTransport.sendStatus(.badRequest, to: writer)
            return
        }
        var rotationToVerify: UUID?
        if let authorizeDownload {
            let decision = authorizeDownload.check(request.headers["Authorization"])
            switch decision {
            case .allowed: break
            case .verifyingRotation(let rotation): rotationToVerify = rotation
            case .challenge, .rejected:
                writer.measurement?.excludeFromPackageMetrics()
                authenticationEvents?.record(decision, peer: writer.channel.remoteAddress?.ipAddress)
                try await HTTPTransport.sendStatus(.unauthorized, headers: [
                    "WWW-Authenticate": "Basic realm=\"JCDS Asset Cache\"", "Cache-Control": "no-store",
                ], to: writer)
                return
            case .unavailable:
                writer.measurement?.excludeFromPackageMetrics()
                try await HTTPTransport.sendStatus(.serviceUnavailable, headers: ["Cache-Control": "no-store"], to: writer)
                return
            }
        }
        if allowedPackages.map({ !$0.contains(filename) }) == true || catalog.map({ $0[filename] == nil }) == true {
            try await HTTPTransport.sendStatus(.notFound, to: writer)
            return
        }

        var responseStarted = false
        do {
            let local: (PackageSpec, FileHandle)?
            if let expected = catalog?[filename] {
                local = try store.openFinal(expected).map { (expected, $0) }
            } else {
                local = try store.openCached(name: filename)
            }
            if local == nil, request.method == .HEAD {
                try await HTTPTransport.sendStatus(.serviceUnavailable, headers: ["Retry-After": "1"], to: writer)
                return
            }
            let file: FileHandle
            let package: PackageSpec
            let source: PackageSource
            let flight: UUID?
            if let (metadata, cached) = local {
                (package, file, source, flight) = (metadata, cached, .local, nil)
            } else {
                let fill: FillResult
                let upstreamStarted = ContinuousClock.now
                do {
                    fill = try await HTTPTransport.requestFill(name: filename, socket: store.controlSocket,
                                                              timeout: .seconds(policy.fillQueueTimeoutSeconds + 45))
                } catch CacheError.fillTimedOut {
                    writer.measurement?.recordUpstream(504, started: upstreamStarted)
                    try await HTTPTransport.sendStatus(.gatewayTimeout, to: writer)
                    return
                } catch {
                    writer.measurement?.recordUpstream(503, started: upstreamStarted)
                    try await HTTPTransport.sendStatus(.serviceUnavailable, headers: ["Retry-After": "1"], to: writer)
                    return
                }
                switch fill {
                case .accepted(let metadata, let id, let origin):
                    writer.measurement?.recordUpstream(202, started: upstreamStarted, flight: id, source: origin)
                    if let expected = catalog?[filename], metadata != expected { throw CacheError.invalidStore }
                    package = metadata
                    if let part = try store.openPart(id) {
                        (file, source, flight) = (part, origin, id)
                    } else if let published = try store.openFinal(package) {
                        (file, source, flight) = (published, .local, nil)
                    } else {
                        throw CacheError.fillFailed
                    }
                case .local(let metadata):
                    writer.measurement?.recordUpstream(200, started: upstreamStarted, source: .local)
                    if let expected = catalog?[filename], metadata != expected { throw CacheError.invalidStore }
                    package = metadata
                    guard let published = try store.openFinal(package) else { throw CacheError.invalidStore }
                    (file, source, flight) = (published, .local, nil)
                case .busy:
                    writer.measurement?.recordUpstream(503, started: upstreamStarted)
                    try await HTTPTransport.sendStatus(.serviceUnavailable, headers: ["Retry-After": "1"], to: writer)
                    return
                case .insufficientStorage:
                    writer.measurement?.recordUpstream(507, started: upstreamStarted)
                    try await HTTPTransport.sendStatus(.insufficientStorage, to: writer)
                    return
                case .missing:
                    writer.measurement?.recordUpstream(404, started: upstreamStarted)
                    try await HTTPTransport.sendStatus(.notFound, to: writer)
                    return
                case .upstreamError:
                    writer.measurement?.recordUpstream(502, started: upstreamStarted)
                    try await HTTPTransport.sendStatus(.badGateway, to: writer)
                    return
                case .upstreamTimeout:
                    writer.measurement?.recordUpstream(504, started: upstreamStarted)
                    try await HTTPTransport.sendStatus(.gatewayTimeout, to: writer)
                    return
                }
            }
            defer { try? file.close() }
            let range: Range<Int64>?
            if request.method == .GET, let value = request.headers.first(name: "Range"),
               request.headers.first(name: "If-Range").map({ $0 == package.etag }) ?? true {
                guard request.headers["Range"].count == 1, let resolved = PackageRange.resolve(value, length: package.length) else {
                    try await HTTPTransport.sendStatus(.rangeNotSatisfiable, headers: [
                        "Content-Range": "bytes */\(package.length)",
                    ], to: writer)
                    return
                }
                range = resolved
            } else {
                range = nil
            }
            var reader = try PackageReader(file: file, package: package, store: store, transfer: flight, range: range)
            if range != nil { try await reader.waitUntilPublished() }
            let first = request.method == .HEAD ? nil : try await reader.next()
            let bodyLength = range.map { $0.upperBound - $0.lowerBound } ?? package.length
            let responseSource = range == nil ? source : .local
            var headers: HTTPHeaders = [
                "Content-Type": "application/octet-stream",
                "Content-Disposition": "attachment; filename=\"\(package.name)\"",
                "Accept-Ranges": "bytes",
                "ETag": package.etag,
                "X-Package-Source": responseSource.rawValue,
            ]
            if let range {
                headers.add(name: "Content-Range", value: "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(package.length)")
            }
            responseStarted = true
            try await HTTPTransport.sendHead(range == nil ? .ok : .partialContent, length: bodyLength, headers: headers, to: writer)
            if let first {
                try await writer.write(.body(.byteBuffer(ByteBuffer(bytes: first))))
                while let data = try await reader.next() {
                    try await writer.write(.body(.byteBuffer(ByteBuffer(bytes: data))))
                }
            }
            try await writer.write(.end(nil))
            // The reader waits for publication before returning the final byte
            // of a fill. A HEAD, truncated response or partial range is not evidence.
            if let rotationToVerify, first != nil, bodyLength == package.length {
                authorizeDownload?.confirm(rotationToVerify)
            }
        } catch where !responseStarted {
            let status: HTTPResponseStatus
            switch error as? CacheError {
            case .fillTimedOut: status = .gatewayTimeout
            case .invalidStore: status = .internalServerError
            default: status = .badGateway
            }
            try await HTTPTransport.sendStatus(status, to: writer)
        }
    }
}
