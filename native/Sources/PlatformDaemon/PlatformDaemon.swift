import CacheTransfer
import CoreFoundation
import Darwin
import Foundation
import OSLog
import PlatformIPC
import Security
import SystemConfiguration
import Synchronization

public enum PlatformDaemon {
    private static let installedDirectory = "/Library/Application Support/ch.appfruit.jcds-cache.platform"

    public static func run(_ service: Service) -> Never {
        let logger = Logger(subsystem: "ch.appfruit.jcds-cache.platform", category: service.rawValue)
        let arguments = Array(CommandLine.arguments.dropFirst())
        do {
            #if DEBUG
            if arguments.count == 4, arguments[0] == "--jamf-live-smoke" {
                guard geteuid() != 0 else { throw POSIXError(.EPERM) }
                Task {
                    do {
                        try await CacheRuntime.runJamfLiveSmoke(
                            service, environmentPath: arguments[1], cacheRoot: arguments[2], filename: arguments[3]
                        )
                        exit(EXIT_SUCCESS)
                    } catch {
                        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                        exit(EXIT_FAILURE)
                    }
                }
                dispatchMain()
            }
            if service == .helper, arguments.count == 2, arguments[0] == "--jamf-preflight" {
                guard geteuid() != 0 else { throw POSIXError(.EPERM) }
                Task {
                    do {
                        let summary = try await JamfPreflight.run(environmentPath: arguments[1])
                        print(summary)
                        exit(EXIT_SUCCESS)
                    } catch {
                        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                        exit(EXIT_FAILURE)
                    }
                }
                dispatchMain()
            }
            let isTLSFixture = arguments.count == 3 && arguments[0] == "--fixture-tls-cache"
            if isTLSFixture || (arguments.count == 2 && ["--fixture-cache", "--fixture-jamf-cache"].contains(arguments[0])) {
                guard geteuid() != 0 else { throw POSIXError(.EPERM) }
                let manifestPath = arguments[1]
                Task {
                    do {
                        if isTLSFixture {
                            let authorize = try DownloadAuthentication.fixtureValidator(keychainPath: arguments[2])
                            try await CacheRuntime.runFixture(service, manifestPath: manifestPath, testKeychainPath: arguments[2],
                                                              authorizeDownload: authorize)
                        } else if arguments[0] == "--fixture-cache" {
                            try await CacheRuntime.runFixture(service, manifestPath: manifestPath)
                        } else {
                            try await CacheRuntime.runJamf(service, configPath: manifestPath, fixture: true) { _ in
                                ProcessInfo.processInfo.environment["JCDS_FIXTURE_SECRET"] ?? ""
                            }
                        }
                        exit(EXIT_SUCCESS)
                    } catch {
                        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                        exit(EXIT_FAILURE)
                    }
                }
                dispatchMain()
            }
            #endif
            if arguments == ["--preferences-roundtrip"], service == .helper {
                guard geteuid() == 0 else { throw POSIXError(.EPERM) }
                try SystemProbes.preferencesRoundTrip()
                print("System-wide prototype preferences written, read and restored")
                exit(EXIT_SUCCESS)
            }
            if arguments == ["--keychain-boot-probe"], service == .helper {
                guard geteuid() == 0 else { throw POSIXError(.EPERM) }
                let bootSession = try SystemProbes.bootSession()
                let before = SystemProbes.consoleState()
                let readable = SystemProbes.fixtureIsReadable()
                let after = SystemProbes.consoleState()
                let timestamp = ISO8601DateFormatter().string(from: Date())
                let evidence = "Keychain boot probe: timestamp=\(timestamp) boot=\(bootSession) uid=\(geteuid()) "
                    + "console-before=\(before) console-after=\(after) fixture-readable=\(readable)"
                logger.notice("\(evidence, privacy: .public)")
                print(evidence)
                exit(readable ? EXIT_SUCCESS : EXIT_FAILURE)
            }
            if arguments.count == 2, arguments[0] == "--validate-jamf-cache" {
                guard geteuid() == 0 else { throw POSIXError(.EPERM) }
                try CacheRuntime.validateJamf(service, configPath: arguments[1]) { try SystemProbes.jamfClientSecret(account: $0) }
                print("\(service.rawValue) configuration validated")
                exit(EXIT_SUCCESS)
            }

            if service == .helper, arguments.count == 2, arguments[0] == "--import-jamf-cache" {
                guard geteuid() == 0 else { throw POSIXError(.EPERM) }
                let store = CachePreferences(supportDirectory: installedDirectory, bootID: try SystemProbes.bootSession().uuidString)
                let revision = try store.importLegacy(path: arguments[1])
                let values = revision.values
                guard let address = values[CacheSetting.listenAddress.rawValue]?.string,
                      let port = values[CacheSetting.listenPort.rawValue]?.integer,
                      let path = values[CacheSetting.readyPath.rawValue]?.string else { throw CacheSettingsError.persistence }
                print("\(revision.id.uuidString) \(address) \(port) \(path)")
                exit(EXIT_SUCCESS)
            }
            if service == .helper, arguments.count == 2, ["--finish-cache-import", "--rollback-cache-import"].contains(arguments[0]),
               let revision = UUID(uuidString: arguments[1]) {
                guard geteuid() == 0 else { throw POSIXError(.EPERM) }
                let store = CachePreferences(supportDirectory: installedDirectory, bootID: try SystemProbes.bootSession().uuidString)
                try store.finishImport(revision, rollback: arguments[0] == "--rollback-cache-import")
                exit(EXIT_SUCCESS)
            }

            let installed = arguments.count == 3 && arguments[0] == "--system" && arguments[2] == "--installed-pilot"
            let settings = try Settings(installed ? Array(arguments.prefix(2)) : arguments)
            let preferences: CachePreferences?
            let tsoWorkaround: TSOWorkaround?
            if installed, try !installationPaused() {
                let bootID = try SystemProbes.bootSession().uuidString
                let store = CachePreferences(supportDirectory: installedDirectory, bootID: bootID)
                tsoWorkaround = service == .helper ? TSOWorkaround(bootID: bootID) : nil
                if service == .helper {
                    do {
                        try store.importLegacyIfNeeded(path: installedDirectory + "/jamf-cache.json")
                    } catch {
                        logger.error("Legacy configuration could not be imported")
                    }
                }
                preferences = store
            } else {
                preferences = nil
                tsoWorkaround = nil
            }
            let revision = try preferences?.selectedRevision()
            let socket = StatusSocket(directory: settings.socketDirectory)
            if service == .helper {
                let listener = try socket.makeListener()
                DispatchQueue(label: "PlatformDaemon.statusSocket").async {
                    socket.serve(listener)
                    logger.error("Helper socket listener exited")
                    exit(EXIT_FAILURE)
                }
            }

            let monitor = preferences != nil ? CacheStatusMonitor() : nil
            let observations = preferences.flatMap { _ in try? ObservabilityStore(directory: installedDirectory) }
            if preferences != nil && observations == nil { logger.error("Observability database could not be opened") }
            let startup = StartupDiagnostics()
            let downloadAuthentication: DownloadAuthentication?
            if service == .gateway, let preferences {
                guard let executable = Bundle.main.executableURL?.path else { throw CacheSettingsError.unavailable }
                downloadAuthentication = DownloadAuthentication(preferences: preferences, executable: executable, observations: observations)
                downloadAuthentication?.reconcile()
            } else {
                downloadAuthentication = nil
            }
            let statusProvider = StatusProvider(service: service, socket: socket, checkSystemKeychain: !settings.sessionProof,
                                                monitor: monitor, preferences: preferences, observations: observations,
                                                startup: startup, downloadAuthentication: downloadAuthentication)
            let delegate = StatusListener(provider: statusProvider)
            let listener = NSXPCListener(machServiceName: service.machName(sessionProof: settings.sessionProof))
            listener.delegate = delegate
            var clientRequirement = settings.clientRequirement
            if let team = settings.developerTeam {
                let broker = try PeerRequirement.developer(team: team, identifier: FillLimit.brokerIdentifier)
                clientRequirement = "(\(clientRequirement)) or (\(broker))"
                if service == .gateway {
                    let cli = try PeerRequirement.developer(team: team, identifier: CSRClient.cliIdentifier)
                    clientRequirement = "(\(clientRequirement)) or (\(cli))"
                }
            }
            listener.setConnectionCodeSigningRequirement(clientRequirement)

            let widgets: WidgetSnapshotListener? = if service == .gateway, let team = settings.developerTeam,
                                                     let preferences, let monitor, let observations {
                try WidgetSnapshotListener(team: team, preferences: preferences, monitor: monitor, observations: observations)
            } else {
                nil
            }
            let bootStatus = statusProvider.snapshot()
            logger.notice("Started with UID \(bootStatus.uid, privacy: .public); test fixture readable: \(bootStatus.fixtureReadable.map(String.init) ?? "not tested", privacy: .public)")
            return withExtendedLifetime((listener, delegate, widgets)) { () -> Never in
                listener.resume()
                widgets?.resume()
                if let preferences {
                    if service == .gateway, let monitor {
                        superviseGateway(revision: revision, preferences: preferences, monitor: monitor,
                                         observations: observations, startup: startup, logger: logger,
                                         downloadAuthentication: downloadAuthentication)
                    } else {
                        Task {
                            var lastTSOError: String?
                            while !Task.isCancelled {
                                if let tsoWorkaround {
                                    do {
                                        let enabled = try preferences.tsoWorkaroundEnabled()
                                        switch try tsoWorkaround.reconcile(enabled: enabled) {
                                        case .disabled: logger.notice("TSO workaround disabled TCP segmentation offload")
                                        case .restored: logger.notice("TSO workaround restored TCP segmentation offload")
                                        case nil: break
                                        }
                                        lastTSOError = nil
                                    } catch {
                                        let message = error.localizedDescription
                                        if lastTSOError != message {
                                            logger.error("TSO workaround could not be applied: \(message, privacy: .public)")
                                            lastTSOError = message
                                        }
                                    }
                                }
                                try? await Task.sleep(for: .seconds(1))
                                do {
                                    try preferences.refreshManaged()
                                    if try preferences.selectedRevision()?.id != revision?.id { exit(EXIT_SUCCESS) }
                                } catch {
                                    logger.error("Cache preference refresh failed")
                                }
                            }
                        }
                        if let revision {
                            Task {
                                await runListener(.helper, revision: revision, preferences: preferences, monitor: monitor,
                                                  observations: observations, startup: startup, logger: logger)
                                exit(EXIT_FAILURE)
                            }
                        }
                    }
                }
                dispatchMain()
            }
        } catch {
            logger.error("Prototype daemon startup failed: \(error.localizedDescription, privacy: .public)")
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func superviseGateway(
        revision: CachePreferences.Revision?, preferences: CachePreferences, monitor: CacheStatusMonitor,
        observations: ObservabilityStore?, startup: StartupDiagnostics, logger: Logger,
        downloadAuthentication: DownloadAuthentication?
    ) {
        let running = Mutex<GatewayListenerControl?>(nil)
        Task {
            var lastTLS: CachePreferences.TLSCandidate?
            var nextPreflight = ContinuousClock.now
            while !Task.isCancelled {
                do {
                    downloadAuthentication?.reconcile()
                    let paused = preferences.gatewayIsPaused()
                    if paused {
                        let control = running.withLock { $0 }
                        monitor.setGatewayAvailability(control == nil ? .paused : .draining)
                        control?.stop()
                    } else if let tls = monitor.tlsIdentity?.certificate {
                        if tls.source == .bootstrap, tls.validUntil.timeIntervalSinceNow < 86_400 {
                            // Managed expiry has no fallback. A bootstrap certificate can renew itself.
                            if monitor.gatewayAvailability != .draining { exit(EXIT_SUCCESS) }
                        } else if tls.validUntil <= .now && monitor.gatewayAvailability != .draining {
                            monitor.setGatewayAvailability(.expired)
                            running.withLock { $0 }?.stop(grace: .zero)
                        }
                    }
                    let candidate = try preferences.tlsCandidate()
                    if lastTLS != candidate || ContinuousClock.now >= nextPreflight {
                        let approved = CacheRuntime.prepareGatewayTLS(candidate: candidate, monitor: monitor)
                        if !paused, candidate.requiresPreflight, approved {
                            try preferences.refreshManaged(approvedTLS: candidate)
                        }
                        lastTLS = candidate
                        nextPreflight = .now + .seconds(5)
                    }
                    if !paused, monitor.gatewayAvailability != .draining,
                       try preferences.selectedRevision()?.id != revision?.id {
                        exit(EXIT_SUCCESS)
                    }
                } catch {
                    logger.error("Gateway configuration refresh failed: \(error.localizedDescription, privacy: .public)")
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        Task {
            while !Task.isCancelled {
                if preferences.gatewayIsPaused() {
                    monitor.setGatewayAvailability(.paused)
                } else if let revision {
                    let control = GatewayListenerControl()
                    running.withLock { $0 = control }
                    if preferences.gatewayIsPaused() {
                        control.stop()
                    } else if (try? preferences.selectedRevision()?.id) == revision.id {
                        monitor.setGatewayAvailability(nil)
                        await runListener(.gateway, revision: revision, preferences: preferences, monitor: monitor,
                                          observations: observations, startup: startup, logger: logger, control: control,
                                          downloadAuthentication: downloadAuthentication)
                    }
                    running.withLock { $0 = nil }
                    if control.isStopped {
                        if monitor.gatewayAvailability == .draining { monitor.setGatewayAvailability(.paused) }
                    } else if monitor.gatewayAvailability != .expired && !preferences.gatewayIsPaused() {
                        exit(EXIT_FAILURE)
                    }
                } else if monitor.gatewayAvailability == .paused {
                    monitor.setGatewayAvailability(nil)
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private static func runListener(
        _ service: Service, revision: CachePreferences.Revision, preferences: CachePreferences, monitor: CacheStatusMonitor?,
        observations: ObservabilityStore?, startup: StartupDiagnostics, logger: Logger, control: GatewayListenerControl? = nil,
        downloadAuthentication: DownloadAuthentication? = nil
    ) async {
        let checkDownload = downloadAuthentication?.packageAuthorization
        while !Task.isCancelled, control?.isStopped != true {
            do {
                try await CacheRuntime.runManaged(service, revision: revision, preferences: preferences, monitor: monitor,
                                                  observations: observations, listenerControl: control,
                                                  authorizeDownload: checkDownload, onReady: { startup.cacheFolder.withLock { $0 = nil } }) { clientID in
                    try SystemProbes.jamfClientSecret(account: clientID, preferences: preferences, revision: revision)
                }
                return
            } catch let issue as CacheFolderIssue {
                let changed = startup.cacheFolder.withLock { current in
                    let changed = current != issue
                    current = issue
                    return changed
                }
                if changed { logger.error("Cache startup blocked by directory permissions") }
                try? await Task.sleep(for: .seconds(2))
            } catch {
                if control?.isStopped != true {
                    preferences.reject(revision.id)
                    logger.error("Cache listener could not start or exited: \(error.localizedDescription, privacy: .public)")
                }
                return
            }
        }
    }

    private static func installationPaused() throws -> Bool {
        let marker = "\(installedDirectory)/.maintenance-boot"
        guard let boot = try? String(contentsOfFile: marker, encoding: .utf8) else { return false }
        return try SystemProbes.bootSession().uuidString.caseInsensitiveCompare(
            boot.trimmingCharacters(in: .whitespacesAndNewlines)
        ) == .orderedSame
    }

}

private struct Settings {
    let clientRequirement: String
    let socketDirectory: String
    let sessionProof: Bool
    let developerTeam: String?

    init(_ arguments: [String]) throws {
        #if DEBUG
        if arguments.count == 3, arguments[0] == "--session-proof", geteuid() != 0 {
            clientRequirement = try PeerRequirement.sessionProof(cdhash: arguments[1])
            socketDirectory = arguments[2]
            sessionProof = true
            developerTeam = nil
            return
        }
        #endif
        guard arguments.count == 2, arguments[0] == "--system", geteuid() == 0 else {
            throw POSIXError(.EPERM)
        }
        clientRequirement = try PeerRequirement.developer(team: arguments[1], identifier: Prototype.appIdentifier)
        socketDirectory = "/Library/Application Support/ch.appfruit.jcds-cache.platform"
        sessionProof = false
        developerTeam = arguments[1]
    }
}

private final class StatusListener: NSObject, NSXPCListenerDelegate {
    private let provider: StatusProvider

    init(provider: StatusProvider) { self.provider = provider }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: StatusProtocol.self)
        connection.exportedObject = provider
        connection.resume()
        return true
    }
}

private final class StartupDiagnostics: Sendable {
    let cacheFolder = Mutex<CacheFolderIssue?>(nil)
}

private final class StatusProvider: NSObject, StatusProtocol, Sendable {
    let service: Service
    let socket: StatusSocket
    let checkSystemKeychain: Bool
    let monitor: CacheStatusMonitor?
    let preferences: CachePreferences?
    let observations: ObservabilityStore?
    private let startup: StartupDiagnostics
    private let downloadAuthentication: DownloadAuthentication?
    private let inspectingDistributionPoints = Mutex(false)

    init(service: Service, socket: StatusSocket, checkSystemKeychain: Bool, monitor: CacheStatusMonitor?,
         preferences: CachePreferences?, observations: ObservabilityStore?, startup: StartupDiagnostics,
         downloadAuthentication: DownloadAuthentication?) {
        self.service = service
        self.socket = socket
        self.checkSystemKeychain = checkSystemKeychain
        self.monitor = monitor
        self.preferences = preferences
        self.observations = observations
        self.startup = startup
        self.downloadAuthentication = downloadAuthentication
    }

    func snapshot() -> Status {
        let probe = SystemProbes.managedPreference()
        let settings = (service == .helper ? preferences : nil).flatMap { preferences -> CacheSettingsSnapshot? in
            let secret = preferences.managedSecretStatus()
            let systemTSOEnabled = try? TSOWorkaround.systemTSOEnabled()
            if secret.forced {
                return try? preferences.snapshot(credentialSource: secret.value == nil ? .unavailable : .managed,
                                                 credentialIsManaged: true, systemTSOEnabled: systemTSOEnabled)
            }
            guard let current = try? preferences.snapshot(credentialSource: .unavailable, systemTSOEnabled: systemTSOEnabled) else {
                return nil
            }
            guard let account = (current.managed[CacheSetting.jamfClientID.rawValue] ?? current.local[CacheSetting.jamfClientID.rawValue]
                    ?? current.active[CacheSetting.jamfClientID.rawValue])?.string,
                  (try? SystemProbes.jamfClientSecret(account: account)) != nil else {
                return current
            }
            return try? preferences.snapshot(credentialSource: .systemKeychain, systemTSOEnabled: systemTSOEnabled)
        }
        let limit = settings.flatMap { settings -> FillLimit? in
            guard let value = settings.active[FillLimit.key]?.integer else { return nil }
            return FillLimit(effective: Int(value), local: settings.local[FillLimit.key]?.integer.map(Int.init),
                             isManaged: settings.forced.contains(FillLimit.key),
                             managedValueIsInvalid: settings.invalidKeys.contains(FillLimit.key))
        }
        return Status(
            service: service, uid: geteuid(), helperReachable: service == .gateway ? socket.isResponsive() : nil,
            fixtureReadable: service == .helper && checkSystemKeychain ? SystemProbes.fixtureIsReadable() : nil,
            managedValue: probe.value, managedValueIsForced: probe.forced, cache: monitor?.snapshot,
            fillLimit: limit, settings: settings, tlsIdentity: monitor?.tlsIdentity,
            cacheFolderIssue: startup.cacheFolder.withLock { $0 }, gatewayAvailability: monitor?.gatewayAvailability,
            jamfPackageActivity: monitor?.jamfPackageActivity, downloadAuthentication: downloadAuthentication?.status
        )
    }

    func readStatus(reply: @escaping (Data?) -> Void) {
        reply(try? JSONEncoder().encode(snapshot()))
    }

    func gatewayCSR(_ regenerate: Bool, authorization: Data, reply: @escaping @Sendable (Data?) -> Void) {
        func respond(_ value: CSRReply) { reply(try? JSONEncoder().encode(value)) }
        guard service == .gateway, let preferences else {
            respond(CSRReply(error: .unavailable))
            return
        }
        if regenerate {
            let rootCLI = authorization.isEmpty && NSXPCConnection.current()?.effectiveUserIdentifier == 0
            guard rootCLI || AdministratorAuthorization.allowsWrite(authorization) else {
                respond(CSRReply(error: .unauthorized))
                return
            }
        }
        do {
            let candidate = try preferences.tlsCandidate()
            let request = try CacheRuntime.gatewayCSR(candidate: candidate, regenerate: regenerate)
            respond(CSRReply(request: request))
        } catch {
            respond(CSRReply(error: .csr))
        }
    }

    func testJamfAuthentication(reply: @escaping @Sendable (Data?) -> Void) {
        guard service == .helper, let preferences, let revision = try? preferences.jamfTestRevision() else {
            reply(try? JSONEncoder().encode(JamfAuthenticationResult.configuration))
            return
        }
        Task {
            let result = await CacheRuntime.testJamfAuthentication(values: revision.values) { clientID in
                try SystemProbes.jamfClientSecret(account: clientID, preferences: preferences, revision: revision)
            }
            reply(try? JSONEncoder().encode(result))
        }
    }

    func inspectJamfDistributionPoints(reply: @escaping @Sendable (Data?) -> Void) {
        guard service == .helper, let preferences, let settings = try? preferences.jamfDistributionPointSettings() else {
            reply(try? JSONEncoder().encode(JamfDistributionPointReport(problem: .configuration)))
            return
        }
        let accepted = inspectingDistributionPoints.withLock { running in
            guard !running else { return false }
            running = true
            return true
        }
        guard accepted else {
            reply(try? JSONEncoder().encode(JamfDistributionPointReport(problem: .unavailable)))
            return
        }
        Task {
            defer { inspectingDistributionPoints.withLock { $0 = false } }
            let result = await CacheRuntime.inspectJamfDistributionPoints(settings) { clientID in
                try SystemProbes.jamfClientSecret(account: clientID, preferences: preferences, revision: settings.revision)
            }
            reply(try? JSONEncoder().encode(result))
        }
    }

    func readObservations(_ data: Data, reply: @escaping (Data?) -> Void) {
        guard service == .gateway, let observations, let preferences, data.count <= 4_096,
              let query = try? JSONDecoder().decode(ObservationQuery.self, from: data) else {
            reply(nil)
            return
        }
        if query.liveChartOffsetSeconds != nil {
            let result = try? observations.query(query, policy: .standard, cacheRoot: nil)
            reply(result.flatMap { try? JSONEncoder().encode($0) })
            return
        }
        let cacheRoot = try? preferences.selectedRevision()?.values[CacheSetting.cacheRoot.rawValue]?.string
        let policy = preferences.observabilityPolicy()
        let result = try? observations.query(query, policy: policy, cacheRoot: cacheRoot)
        // A concurrent Debug disable must also redact the response already being built.
        if let result, result.debugEnabled && !preferences.observabilityPolicy().debug {
            reply(nil)
        } else {
            reply(result.flatMap { try? JSONEncoder().encode($0) })
        }
    }

    func setFillLimit(_ value: Int, authorization: Data, reply: @escaping @Sendable (String?) -> Void) {
        guard FillLimit.values.contains(value) else { reply(FillLimitError.invalidValue.rawValue); return }
        guard service == .helper, let preferences else { reply(FillLimitError.unavailable.rawValue); return }
        guard AdministratorAuthorization.allowsWrite(authorization) else { reply(FillLimitError.unauthorized.rawValue); return }
        do {
            let settings = try preferences.snapshot(credentialSource: .unavailable)
            try preferences.save(.init(expectedLocal: settings.local, values: [FillLimit.key: .integer(Int64(value))], removed: []))
            reply(nil)
        } catch let error as CacheSettingsError {
            reply(FillLimitError(rawValue: error.rawValue)?.rawValue ?? FillLimitError.persistence.rawValue)
        } catch {
            reply(FillLimitError.persistence.rawValue)
        }
    }

    func setCacheSettings(_ payload: Data, authorization: Data, reply: @escaping @Sendable (String?) -> Void) {
        guard service == .helper, let preferences else { reply(CacheSettingsError.unavailable.rawValue); return }
        guard AdministratorAuthorization.allowsWrite(authorization) else { reply(CacheSettingsError.unauthorized.rawValue); return }
        guard payload.count <= CacheSettingsChange.maximumBytes,
              let change = try? PropertyListDecoder().decode(CacheSettingsChange.self, from: payload) else {
            reply(CacheSettingsError.invalidValue.rawValue)
            return
        }
        do {
            try preferences.save(change)
            reply(nil)
        } catch let error as CacheSettingsError {
            reply(error.rawValue)
        } catch {
            reply(CacheSettingsError.persistence.rawValue)
        }
    }

    func readCachedPackage(_ name: String, reply: @escaping @Sendable (Data?) -> Void) {
        guard service == .helper, let preferences else { reply(nil); return }
        do {
            let details = try CacheRuntime.cachedPackage(named: name, preferences: preferences)
            reply(try JSONEncoder().encode(details))
        } catch {
            reply(nil)
        }
    }

    func removeCachedPackage(_ payload: Data, authorization: Data, reply: @escaping @Sendable (String?) -> Void) {
        guard service == .helper, let preferences else { reply(CachedPackageError.unavailable.rawValue); return }
        guard AdministratorAuthorization.allowsWrite(authorization) else { reply(CachedPackageError.unauthorized.rawValue); return }
        guard payload.count <= CachedPackageIdentity.maximumEncodedBytes,
              let identity = try? JSONDecoder().decode(CachedPackageIdentity.self, from: payload) else {
            reply(CachedPackageError.invalidPackage.rawValue)
            return
        }
        do {
            let bytes = try CacheRuntime.removeCachedPackage(identity, preferences: preferences)
            var event = ObservedEvent(kind: .storage, level: .success, title: "Paket manuell aus Cache entfernt")
            event.filename = identity.name
            event.bytes = bytes
            event.origin = .local
            observations?.record(event)
            reply(nil)
        } catch let error as CachedPackageError {
            reply(error.rawValue)
        } catch {
            reply(CachedPackageError.storage.rawValue)
        }
    }

    func repairCacheFolder(authorization: Data, reply: @escaping @Sendable (String?) -> Void) {
        guard service == .helper, let preferences else { reply(CacheSettingsError.unavailable.rawValue); return }
        guard AdministratorAuthorization.allowsWrite(authorization) else { reply(CacheSettingsError.unauthorized.rawValue); return }
        do {
            try CacheRuntime.repairCacheFolder(preferences: preferences)
            reply(nil)
        } catch {
            reply(CacheSettingsError.folderRepair.rawValue)
        }
    }

    func changeDownloadAuthentication(_ action: String, authorization: Data, reply: @escaping @Sendable (Data?) -> Void) {
        let result: DownloadAuthenticationReply
        if let downloadAuthentication, let action = DownloadAuthenticationAction(rawValue: action) {
            if AdministratorAuthorization.allowsWrite(authorization) {
                do { result = try downloadAuthentication.perform(action) }
                catch let problem as DownloadAuthenticationReply.Problem { result = .init(problem: problem) }
                catch { result = .init(problem: .unavailable) }
            } else {
                result = .init(problem: .unauthorized)
            }
        } else {
            result = .init(problem: .unavailable)
        }
        reply(try? JSONEncoder().encode(result))
    }

    func setJamfSecret(_ secret: Data, account: String, authorization: Data, reply: @escaping @Sendable (String?) -> Void) {
        guard service == .helper, let preferences, let executable = Bundle.main.executableURL?.path else {
            reply(CacheSettingsError.unavailable.rawValue)
            return
        }
        guard AdministratorAuthorization.allowsWrite(authorization) else {
            reply(CacheSettingsError.unauthorized.rawValue)
            return
        }
        do {
            try preferences.saveJamfSecret(secret, account: account) { bytes, clientID in
                try JamfKeychain.store(bytes, account: clientID, executable: executable)
            }
            reply(nil)
        } catch let error as CacheSettingsError {
            reply(error.rawValue)
        } catch {
            reply(CacheSettingsError.persistence.rawValue)
        }
    }

}

private enum SystemProbes {
    static func bootSession() throws -> UUID {
        var bytes = [UInt8](repeating: 0, count: 64)
        var size = bytes.count
        let result = bytes.withUnsafeMutableBytes {
            sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0)
        }
        guard result == 0,
              let bootSession = UUID(uuidString: String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)) else {
            throw POSIXError(.EIO)
        }
        return bootSession
    }

    static func consoleState() -> String {
        var device = stat()
        guard stat("/dev/console", &device) == 0 else { return "unknown" }
        let user = SCDynamicStoreCopyConsoleUser(nil, nil, nil) as String?
        if let user, user != "loginwindow" { return "user-present" }
        // The dynamic store can also return nil on error. Check the console device independently.
        return device.st_uid == 0 ? "no-user" : "unknown"
    }

    static func managedPreference() -> (value: String?, forced: Bool) {
        let domain = Prototype.preferencesDomain as CFString
        let key = Prototype.managedKey as CFString
        let value = CFPreferencesCopyAppValue(key, domain) as? String
        return (value.map { String($0.prefix(80)) }, CFPreferencesAppValueIsForced(key, domain))
    }

    static func preferencesRoundTrip() throws {
        let domain = Prototype.preferencesDomain as CFString
        let key = "PlatformRoundTrip" as CFString
        let oldValue = CFPreferencesCopyValue(key, domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
        let probe = UUID().uuidString
        CFPreferencesSetValue(key, probe as CFString, domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
        let saved = CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
        let readBack = CFPreferencesCopyValue(key, domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost) as? String
        CFPreferencesSetValue(key, oldValue, domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
        let restored = CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
        guard saved, readBack == probe, restored else { throw POSIXError(.EIO) }
    }

    static func fixtureIsReadable() -> Bool {
        keychainValue(service: Prototype.preferencesDomain, account: Prototype.fixtureAccount) != nil
    }

    static func jamfClientSecret(account: String, preferences: CachePreferences? = nil,
                                 revision: CachePreferences.Revision? = nil) throws -> String {
        if let managed = preferences?.managedSecretStatus(for: revision), managed.forced {
            guard let secret = managed.value else { throw POSIXError(.EACCES) }
            return secret
        }
        guard let data = keychainValue(service: JamfKeychain.service, account: account),
              let secret = String(data: data, encoding: .utf8), !secret.isEmpty else { throw POSIXError(.EACCES) }
        return secret
    }

    // An explicit file-based System Keychain search works in the boot-time daemon context.
    private static func keychainValue(service: String, account: String) -> Data? {
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return nil }
        var keychain: SecKeychain?
        guard SecKeychainOpen("/Library/Keychains/System.keychain", &keychain) == errSecSuccess,
              let keychain else { return nil }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecMatchSearchList: [keychain],
            kSecMatchLimit: kSecMatchLimitOne,
            kSecReturnData: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }
}
