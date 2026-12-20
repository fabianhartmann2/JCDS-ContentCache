import CoreFoundation
import Darwin
import Foundation
import PlatformIPC

/// Both launchd jobs share a single persisted preference transaction. Each listener
/// acknowledges its own revision before either one serves requests with it.
public struct CachePreferences: Sendable {
    public static let domain = FillLimit.preferencesDomain
    public static let gatewayPausedKey = CacheSettingsChange.gatewayPausedKey
    private static let tlsNameKeys = Set([CacheSetting.gatewayHostname, .tlsSANs].map(\.rawValue))
    private static let tlsSelectionKeys = tlsNameKeys.union(tlsKeys).union([CacheSetting.listenAddress.rawValue])
    private static let tsoKey = CacheSetting.tsoWorkaroundEnabled.rawValue
    private static let credentialKey = "jamfClientSecret"
    private let lockPath: String
    let supportDirectory: String
    private let bootID: String
    private let storageDomain: String
    private let systemWide: Bool

    public init(supportDirectory: String, bootID: String) {
        self.init(supportDirectory: supportDirectory, bootID: bootID, storageDomain: Self.domain, systemWide: true)
    }

    init(supportDirectory: String, bootID: String, storageDomain: String, systemWide: Bool) {
        self.supportDirectory = supportDirectory
        lockPath = supportDirectory + "/.settings.lock"
        self.bootID = bootID
        self.storageDomain = storageDomain
        self.systemWide = systemWide
    }

    public struct Revision: Codable, Equatable, Sendable {
        public let id: UUID
        public let values: [String: CacheSettingValue]
        let tlsManaged: Bool?
        let tlsValidUntil: Date?

        init(id: UUID = UUID(), values: [String: CacheSettingValue], tlsManaged: Bool? = nil, tlsValidUntil: Date? = nil) {
            self.id = id
            self.values = values
            self.tlsManaged = tlsManaged
            self.tlsValidUntil = tlsValidUntil
        }
    }

    struct Pending: Codable, Equatable {
        var revision: Revision
        let local: [String: CacheSettingValue]
        let bootID: String
        let deadline: Date
        var ready: [String: Int32] = [:]
        var importBackup: ImportBackup?
    }

    struct ImportBackup: Codable, Equatable {
        let installed: UUID
        let local: [String: CacheSettingValue]
        let confirmed: Revision?
    }

    struct State: Codable, Equatable {
        var local: [String: CacheSettingValue] = [:]
        var confirmed: Revision?
        var pending: Pending?
        var failure: CacheSettingsSnapshot.Phase?
        var rejected: [String: CacheSettingValue]?
        var migrated = false
        var importBackup: ImportBackup?
    }

    struct Managed {
        var values: [String: CacheSettingValue] = [:]
        var forced: Set<String> = []
        var invalid: Set<String> = []

        var invalidListenerSettings: Set<String> { invalid.subtracting([CachePreferences.tsoKey]) }
    }

    public func importLegacyIfNeeded(path: String) throws {
        try transaction { state in
            guard !state.migrated else { return }
            var metadata = stat()
            let found = lstat(path, &metadata) == 0
            guard found || errno == ENOENT else { throw CacheSettingsError.persistence }
            if found {
                var imported = try JamfCacheConfig.load(path: path, fixture: false).preferenceValues
                let domain = storageDomain as CFString
                let key = FillLimit.key as CFString
                if let raw = CFPreferencesCopyValue(key, domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost),
                   let value = Self.preferenceValue(raw, as: .integer), FillLimit.values.contains(Int(value.integer ?? 0)) {
                    imported[FillLimit.key] = value
                }
                state.local = imported.merging(state.local) { _, existing in existing }
            }
            state.migrated = true
        }
        try refreshManaged()
    }

    @discardableResult
    public func importLegacy(path: String) throws -> Revision {
        let imported = try JamfCacheConfig.load(path: path, fixture: false).preferenceValues
        return try transaction { state in
            guard state.pending == nil else { throw CacheSettingsError.applying }
            let managed = readManaged()
            let local = imported.merging(state.local.filter { managed.forced.contains($0.key) }) { _, existing in existing }
            state.migrated = true
            _ = try stage(local, managed: managed, state: &state, importing: true)
            guard let pending = state.pending else { throw CacheSettingsError.persistence }
            return pending.revision
        }
    }

    public func finishImport(_ revision: UUID, rollback: Bool) throws {
        try transaction { state in
            if rollback, state.pending?.revision.id == revision {
                state.rejected = state.pending?.revision.values
                state.pending = nil
                state.failure = .failed
                return
            }
            guard let backup = state.importBackup, backup.installed == revision, state.confirmed?.id == revision,
                  state.pending == nil else {
                if rollback, state.confirmed?.id != revision { return }
                throw CacheSettingsError.conflict
            }
            if rollback {
                state.rejected = state.confirmed?.values
                state.local = backup.local
                state.confirmed = backup.confirmed
                state.failure = .failed
            }
            state.importBackup = nil
        }
    }

    public func refreshManaged(approvedTLS: TLSCandidate? = nil) throws {
        try transaction { state in
            expire(&state)
            let managed = readManaged()
            if gatewayPausePolicy(managed).isPaused {
                state.pending = nil
                state.rejected = nil
                state.failure = nil
                return
            }
            if let pending = state.pending {
                // A profile can change while the listeners are starting. Discard a
                // superseded candidate before either listener is allowed to serve it.
                if !managed.invalidListenerSettings.isEmpty || Self.resolve(local: pending.local, managed: managed, confirmed: state.confirmed) != pending.revision.values {
                    state.pending = nil
                } else {
                    return
                }
            }
            guard state.migrated else { return }
            let desired = Self.resolve(local: state.local, managed: managed, confirmed: state.confirmed)
            if !managed.invalidListenerSettings.isEmpty {
                state.failure = .invalidProfile
                return
            }
            if desired == state.confirmed?.values {
                state.rejected = nil
                state.failure = nil
                return
            }
            guard desired != state.rejected else { return }
            let candidate = Self.tlsCandidate(desired, confirmed: state.confirmed, managed: managed)
            if candidate.requiresPreflight && approvedTLS != candidate { return }
            // An empty machine can expose settings without starting HTTPS.
            guard state.confirmed != nil || Self.hasRequiredValues(desired) else {
                state.failure = nil
                return
            }
            do {
                try stage(state.local, managed: managed, state: &state)
            } catch {
                state.failure = managed.forced.isEmpty ? .failed : .invalidProfile
                state.rejected = desired
            }
        }
    }

    public func save(_ change: CacheSettingsChange) throws {
        try transaction { state in
            if let paused = change.gatewayPaused {
                guard change.values.isEmpty, change.removed.isEmpty, change.webhookURL == nil else {
                    throw CacheSettingsError.invalidValue
                }
                try saveLocalGatewayPause(paused, managed: readManaged())
                return
            }
            expire(&state)
            guard state.pending == nil else { throw CacheSettingsError.applying }
            if let url = change.webhookURL {
                guard change.values.isEmpty, change.removed.isEmpty else { throw CacheSettingsError.invalidValue }
                guard !readWebhookURL().forced else { throw CacheSettingsError.managed }
                try saveWebhookURL(url)
                return
            }
            let edited = Set(change.values.keys).union(change.removed)
            let managed = readManaged()
            guard edited.isDisjoint(with: managed.forced) else { throw CacheSettingsError.managed }
            guard change.expectedLocal == state.local else { throw CacheSettingsError.conflict }
            guard Set(change.values.keys).isDisjoint(with: change.removed),
                  edited.allSatisfy({ CacheSetting(rawValue: $0)?.isConfigurable == true }),
                  change.values[CacheSetting.allowedPackageNames.rawValue] == nil,
                  change.values.allSatisfy({ CacheSetting(rawValue: $0.key)?.kind == $0.value.kind }) else {
                throw CacheSettingsError.invalidValue
            }
            var local = state.local.merging(change.values) { _, new in new }
            for key in change.removed { local[key] = nil }
            if edited == [Self.tsoKey] {
                state.local = local
                return
            }
            state.migrated = true
            let desired = Self.resolve(local: local, managed: managed, confirmed: state.confirmed)
            if state.confirmed == nil && !Self.hasRequiredValues(desired) {
                guard managed.invalidListenerSettings.isEmpty, MetricsInventoryPolicy(values: desired) != nil,
                      ObservabilityPolicy.isValid(desired), MetricsWebhookPolicy.isValid(desired),
                      try PropertyListEncoder().encode(desired).count <= CacheSettingsChange.maximumBytes else {
                    throw CacheSettingsError.invalidValue
                }
                state.local = local
                state.rejected = nil
                state.failure = nil
            } else if gatewayPausePolicy(managed).isPaused
                        || Self.tlsCandidate(desired, confirmed: state.confirmed, managed: managed).requiresPreflight {
                try Self.validate(desired, managed: managed)
                state.local = local
                state.rejected = nil
                state.failure = nil
            } else {
                try stage(local, managed: managed, state: &state)
            }
        }
    }

    public func tsoWorkaroundEnabled() throws -> Bool {
        try transaction(persist: false) { state in
            Self.tsoWorkaroundEnabled(local: state.local, managed: readManaged())
        }
    }

    static func tsoWorkaroundEnabled(local: [String: CacheSettingValue], managed: Managed) -> Bool {
        if managed.forced.contains(tsoKey) { return managed.values[tsoKey]?.boolean == true }
        return local[tsoKey]?.boolean == true
    }

    public func snapshot(credentialSource: CacheSettingsSnapshot.CredentialSource, credentialIsManaged: Bool? = nil,
                         systemTSOEnabled: Bool? = nil) throws -> CacheSettingsSnapshot {
        try transaction { state in
            var managed = readManaged()
            let webhook = readWebhookURL()
            if webhook.forced {
                managed.forced.insert(CacheSettingsChange.webhookURLKey)
                if webhook.url == nil { managed.invalid.insert(CacheSettingsChange.webhookURLKey) }
            }
            let phase = state.pending != nil ? .applying : state.failure ?? (state.confirmed == nil ? .unconfigured : .active)
            return CacheSettingsSnapshot(local: state.local, managed: managed.values, forced: managed.forced,
                                         active: state.confirmed?.values ?? [:], phase: phase,
                                         credentialSource: credentialSource, invalidKeys: managed.invalid,
                                         credentialIsManaged: credentialIsManaged, webhookURLConfigured: webhook.url != nil,
                                         systemTSOEnabled: systemTSOEnabled, gatewayPause: gatewayPausePolicy(managed))
        }
    }

    private var webhookURLFile: String { supportDirectory + "/.metrics-webhook-url" }

    private func saveWebhookURL(_ value: String) throws {
        guard value.isEmpty || MetricsWebhookPolicy.endpoint(value) != nil else { throw CacheSettingsError.invalidValue }
        if value.isEmpty {
            guard unlink(webhookURLFile) == 0 || errno == ENOENT else { throw CacheSettingsError.persistence }
        } else {
            let temporary = supportDirectory + "/.webhook-url-" + UUID().uuidString
            let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CacheSettingsError.persistence }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close(); _ = unlink(temporary) }
            try file.write(contentsOf: Data(value.utf8))
            try file.synchronize()
            guard rename(temporary, webhookURLFile) == 0 else { throw CacheSettingsError.persistence }
        }
    }

    private func readWebhookURL() -> (forced: Bool, url: URL?) {
        let domain = storageDomain as CFString
        let key = CacheSettingsChange.webhookURLKey as CFString
        _ = CFPreferencesAppSynchronize(domain)
        if CFPreferencesAppValueIsForced(key, domain) {
            let value = CFPreferencesCopyAppValue(key, domain) as? String
            return (true, value.flatMap(MetricsWebhookPolicy.endpoint))
        }
        let url = (try? MetricsWebhookPolicy.readProtectedFile(webhookURLFile, maximum: CacheSettingsChange.maximumWebhookURLBytes,
                                                              allowGroupRead: false))
            .flatMap { String(data: $0, encoding: .utf8) }
            .flatMap(MetricsWebhookPolicy.endpoint)
        return (false, url)
    }

    func effectiveMetricsWebhook(_ revision: UUID) -> MetricsWebhookPolicy? {
        try? transaction { state in
            guard state.pending == nil, let confirmed = state.confirmed, confirmed.id == revision else { return nil }
            let managed = readManaged()
            let requested = Self.resolve(local: state.local, managed: managed, confirmed: confirmed)
            let keys = MetricsWebhookPolicy.preferenceKeys
            let matches = managed.invalid.isDisjoint(with: keys) && keys.allSatisfy {
                requested[$0] == (confirmed.values[$0] ?? CacheSetting(rawValue: $0)?.defaultValue)
            }
            return MetricsWebhookPolicy(values: confirmed.values, url: matches ? readWebhookURL().url : nil)
        }
    }

    public func saveJamfSecret(_ secret: Data, account: String, write: (Data, String) throws -> Void) throws {
        try transaction { state in
            guard CacheSettingsClient.validSecret(secret, account: account) else { throw CacheSettingsError.invalidValue }
            guard !managedSecretStatus().forced else { throw CacheSettingsError.managed }
            let managed = readManaged()
            let key = CacheSetting.jamfClientID.rawValue
            if managed.forced.contains(key), managed.values[key]?.string != account { throw CacheSettingsError.managed }
            try write(secret, account)
            state.rejected = nil
        }
    }

    // Hold the configuration lock across a local cache operation so a cache
    // directory change cannot stage a migration ahead of a confirmed deletion.
    func withActiveCacheRoot<T>(_ operation: (String) throws -> T) throws -> T {
        try transaction(persist: false) { state in
            expire(&state)
            guard state.pending == nil else { throw CachedPackageError.applying }
            guard let root = state.confirmed?.values[CacheSetting.cacheRoot.rawValue]?.string else {
                throw CachedPackageError.unavailable
            }
            return try operation(root)
        }
    }

    public func confirmedCacheRoot() -> String? {
        try? transaction(persist: false) { $0.confirmed?.values[CacheSetting.cacheRoot.rawValue]?.string }
    }

    public func selectedRevision() throws -> Revision? {
        try transaction { state in
            expire(&state)
            return state.pending?.revision ?? state.confirmed
        }
    }

    public func canServe(_ revision: UUID) -> Bool {
        (try? transaction { state in state.pending == nil && state.confirmed?.id == revision }) == true
    }

    public func effectiveFillLimit(_ revision: UUID) -> Int? {
        try? transaction { state in
            guard state.confirmed?.id == revision, let value = state.confirmed?.values[FillLimit.key]?.integer else { return nil }
            return Int(value)
        }
    }

    func effectiveMetricsInventory(_ revision: UUID) -> MetricsInventoryPolicy? {
        try? transaction { state in
            guard state.pending == nil, let confirmed = state.confirmed, confirmed.id == revision else { return nil }
            return MetricsInventoryPolicy(values: confirmed.values)
        }
    }

    public func observabilityPolicy(_ revision: UUID? = nil) -> ObservabilityPolicy {
        (try? transaction { state in
            guard let confirmed = state.confirmed else { return .standard }
            if let revision, revision != confirmed.id || state.pending != nil { return .standard }
            return ObservabilityPolicy(values: confirmed.values)
        }) ?? .standard
    }

    public func ready(_ service: Service, revision: UUID, tlsValidUntil: Date? = nil) throws {
        try transaction { state in
            expire(&state)
            guard var pending = state.pending, pending.revision.id == revision else { return }
            let managed = readManaged()
            guard !gatewayPausePolicy(managed).isPaused, managed.invalidListenerSettings.isEmpty,
                  Self.resolve(local: pending.local, managed: managed, confirmed: state.confirmed) == pending.revision.values else {
                state.pending = nil
                return
            }
            pending.ready[service.rawValue] = getpid()
            if service == .gateway, let tlsValidUntil {
                pending.revision = Revision(id: revision, values: pending.revision.values,
                                            tlsManaged: pending.revision.tlsManaged, tlsValidUntil: tlsValidUntil)
            }
            if Service.allCases.allSatisfy({ item in
                pending.ready[item.rawValue].map { kill($0, 0) == 0 } == true
            }) {
                state.confirmed = pending.revision
                state.local = pending.local
                state.importBackup = pending.importBackup
                state.failure = nil
                state.rejected = nil
                state.pending = nil
            } else {
                state.pending = pending
            }
        }
    }

    public func reject(_ revision: UUID) {
        try? transaction { state in
            guard state.pending?.revision.id == revision else { return }
            state.rejected = state.pending?.revision.values
            state.failure = .failed
            state.pending = nil
        }
    }

    /// Secrets are read only by the signed helper and never enter an XPC reply
    /// or the persisted configuration transaction.
    public func managedSecretStatus(for revision: Revision? = nil) -> (forced: Bool, value: String?) {
        let domain = storageDomain as CFString
        let key = Self.credentialKey as CFString
        _ = CFPreferencesAppSynchronize(domain)
        guard CFPreferencesAppValueIsForced(key, domain) else { return (false, nil) }
        if let revision {
            let connectionMatches = (try? transaction { state in
                let managed = readManaged()
                let local = state.pending?.revision.id == revision.id ? state.pending?.local ?? state.local : state.local
                let requested = Self.resolve(local: local, managed: managed)
                let keys = [CacheSetting.jamfBaseURL, .jamfClientID].map(\.rawValue)
                return managed.invalid.isDisjoint(with: keys) && keys.allSatisfy { requested[$0] == revision.values[$0] }
            }) == true
            guard connectionMatches else { return (true, nil) }
        }
        let value = CFPreferencesCopyAppValue(key, domain) as? String
        return (true, value.flatMap { (1...16_384).contains($0.utf8.count) ? $0 : nil })
    }

    private static let tlsKeys = [CacheSetting.tlsCertificateSHA256.rawValue, CacheSetting.tlsCertificateBundlePEMBase64.rawValue]

    static func resolve(local: [String: CacheSettingValue], managed: Managed,
                        confirmed: Revision? = nil, at now: Date = .now) -> [String: CacheSettingValue] {
        var values = CacheSetting.defaults.merging(local) { _, local in local }.merging(managed.values) { _, forced in forced }
        values[gatewayPausedKey] = nil
        values[tsoKey] = nil
        for key in CacheSetting.allCases where !key.isConfigurable {
            values[key.rawValue] = key.defaultValue
        }
        // Honour existing managed scopes. A legacy local list is no longer an app preference.
        let packageList = CacheSetting.allowedPackageNames.rawValue
        values[packageList] = managed.values[packageList]
        // A profile supplying one half of the identity must not be evaluated
        // against the other half from a separate local identity.
        let forcedTLS = Set(tlsKeys.filter(managed.forced.contains))
        if forcedTLS.count == 1 {
            for key in tlsKeys where !forcedTLS.contains(key) { values[key] = nil }
        }
        if let confirmed, confirmed.tlsManaged == true,
           let expiration = confirmed.tlsValidUntil,
           expiration > now || tlsNameKeys.contains(where: { values[$0] != confirmed.values[$0] }),
           managed.forced.isDisjoint(with: tlsKeys), tlsKeys.allSatisfy({ values[$0] == nil }) {
            for key in tlsKeys { values[key] = confirmed.values[key] }
        }
        return values
    }

    public func jamfTestRevision() throws -> Revision {
        try transaction { state in
            try jamfTestRevision(state, managed: readManaged())
        }
    }

    public func jamfDistributionPointSettings() throws -> JamfDistributionPointSettings {
        try transaction(persist: false) { state in
            let managed = readManaged()
            let revision = try jamfTestRevision(state, managed: managed)
            let active = state.confirmed?.values ?? [:]
            let desired = Self.resolve(local: state.local, managed: managed, confirmed: state.confirmed)
            let desiredNames = managed.invalid.isDisjoint(with: Self.tlsNameKeys) ? JamfCacheConfig.gatewayDNSNames(desired) : []
            let port = active[CacheSetting.listenPort.rawValue]?.integer ?? desired[CacheSetting.listenPort.rawValue]?.integer
            guard let port, (1...65_535).contains(port) else { throw CacheSettingsError.invalidValue }
            let target = JamfDistributionPointTarget(
                hostname: active[CacheSetting.gatewayHostname.rawValue]?.string,
                dnsSANs: JamfCacheConfig.gatewayDNSNames(active), desiredNames: desiredNames, cachePort: Int(port)
            )
            guard target.hasNames else { throw CacheSettingsError.invalidValue }
            return JamfDistributionPointSettings(revision: revision, target: target)
        }
    }

    private func jamfTestRevision(_ state: State, managed: Managed) throws -> Revision {
        guard state.pending == nil else { throw CacheSettingsError.applying }
        let connectionKeys = Set([CacheSetting.jamfBaseURL, .jamfClientID, .jamfTokenPath].map(\.rawValue))
        guard managed.invalid.isDisjoint(with: connectionKeys) else { throw CacheSettingsError.invalidValue }
        return state.confirmed ?? Revision(values: Self.resolve(local: state.local, managed: managed))
    }

    func cacheMigrationSource(for revision: UUID) throws -> String? {
        try transaction { state in
            guard let pending = state.pending, pending.revision.id == revision,
                  let source = state.confirmed?.values[CacheSetting.cacheRoot.rawValue]?.string,
                  source != pending.revision.values[CacheSetting.cacheRoot.rawValue]?.string else { return nil }
            return source
        }
    }

    func helperReadyForCacheMigration(_ revision: UUID) throws -> Bool {
        try transaction { state in
            expire(&state)
            guard let pending = state.pending, pending.revision.id == revision else { throw CacheSettingsError.activation }
            return pending.ready[Service.helper.rawValue].map { kill($0, 0) == 0 } ?? false
        }
    }

    public struct TLSCandidate: Equatable, Sendable {
        public let values: [String: CacheSettingValue]
        public let activeHostname: String?
        public let namesAreInvalid: Bool
        public let requiresPreflight: Bool
    }

    public func gatewayIsPaused() -> Bool {
        gatewayPausePolicy(readManaged()).isPaused
    }

    public func downloadAuthenticationPolicy() -> DownloadAuthenticationPolicy {
        let domain = storageDomain as CFString
        let key = DownloadAuthenticationPolicy.requirementKey as CFString
        _ = CFPreferencesAppSynchronize(domain)
        let forced = CFPreferencesAppValueIsForced(key, domain)
        let managed = forced ? CFPreferencesCopyAppValue(key, domain).flatMap {
            Self.preferenceValue($0, as: .boolean)?.boolean
        } : nil
        return .init(localRequired: localDownloadPreference(key), isManaged: forced, managedRequired: managed)
    }

    public func setDownloadAuthenticationRequired(_ required: Bool) throws {
        guard !downloadAuthenticationPolicy().isManaged else { throw CacheSettingsError.managed }
        try saveDownloadPreference(required, key: DownloadAuthenticationPolicy.requirementKey as CFString)
    }

    public func downloadCredentialsWereProvisioned() -> Bool {
        localDownloadPreference("downloadCredentialsProvisioned" as CFString)
    }

    public func markDownloadCredentialsProvisioned() throws {
        try saveDownloadPreference(true, key: "downloadCredentialsProvisioned" as CFString)
    }

    private func localDownloadPreference(_ key: CFString) -> Bool {
        let domain = storageDomain as CFString
        _ = CFPreferencesSynchronize(domain, pauseUser, pauseHost)
        return CFPreferencesCopyValue(key, domain, pauseUser, pauseHost).flatMap {
            Self.preferenceValue($0, as: .boolean)?.boolean
        } ?? false
    }

    private func saveDownloadPreference(_ value: Bool, key: CFString) throws {
        let domain = storageDomain as CFString
        guard CFPreferencesSynchronize(domain, pauseUser, pauseHost) else { throw CacheSettingsError.persistence }
        let previous = CFPreferencesCopyValue(key, domain, pauseUser, pauseHost)
        CFPreferencesSetValue(key, value ? kCFBooleanTrue : kCFBooleanFalse, domain, pauseUser, pauseHost)
        guard CFPreferencesSynchronize(domain, pauseUser, pauseHost) else {
            CFPreferencesSetValue(key, previous, domain, pauseUser, pauseHost)
            _ = CFPreferencesSynchronize(domain, pauseUser, pauseHost)
            throw CacheSettingsError.persistence
        }
    }

    private var pauseUser: CFString { systemWide ? kCFPreferencesAnyUser : kCFPreferencesCurrentUser }
    private var pauseHost: CFString { systemWide ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost }

    private func gatewayPausePolicy(_ managed: Managed) -> GatewayPausePolicy {
        let domain = storageDomain as CFString
        let key = Self.gatewayPausedKey
        _ = CFPreferencesSynchronize(domain, pauseUser, pauseHost)
        let local = CFPreferencesCopyValue(key as CFString, domain, pauseUser, pauseHost)
            .flatMap { Self.preferenceValue($0, as: .boolean)?.boolean } ?? false
        return GatewayPausePolicy(localPaused: local, isManaged: managed.forced.contains(key),
                                  managedPaused: managed.values[key]?.boolean)
    }

    // The listener reads this Boolean independently of configuration revisions and their rollbacks.
    func saveLocalGatewayPause(_ paused: Bool, managed: Managed) throws {
        let key = Self.gatewayPausedKey as CFString
        let domain = storageDomain as CFString
        guard !managed.forced.contains(Self.gatewayPausedKey) else { throw CacheSettingsError.managed }
        guard CFPreferencesSynchronize(domain, pauseUser, pauseHost) else { throw CacheSettingsError.persistence }
        let previous = CFPreferencesCopyValue(key, domain, pauseUser, pauseHost)
        CFPreferencesSetValue(key, paused ? kCFBooleanTrue : kCFBooleanFalse, domain, pauseUser, pauseHost)
        guard CFPreferencesSynchronize(domain, pauseUser, pauseHost) else {
            CFPreferencesSetValue(key, previous, domain, pauseUser, pauseHost)
            _ = CFPreferencesSynchronize(domain, pauseUser, pauseHost)
            throw CacheSettingsError.persistence
        }
    }

    public func tlsCandidate() throws -> TLSCandidate {
        try transaction(persist: false) { state in
            let managed = readManaged()
            let local = state.pending?.local ?? state.local
            return Self.tlsCandidate(Self.resolve(local: local, managed: managed, confirmed: state.confirmed),
                                     confirmed: state.confirmed, managed: managed)
        }
    }

    private static func tlsCandidate(_ desired: [String: CacheSettingValue], confirmed: Revision?,
                                     managed: Managed) -> TLSCandidate {
        let selection = desired.filter { tlsSelectionKeys.contains($0.key) }
        let active = confirmed?.values.filter { tlsSelectionKeys.contains($0.key) }
        let certificateConfigured = tlsKeys.contains { selection[$0] != nil }
        return TLSCandidate(values: selection, activeHostname: active?[CacheSetting.gatewayHostname.rawValue]?.string,
                            namesAreInvalid: !managed.invalid.isDisjoint(with: tlsNameKeys),
                            requiresPreflight: selection != active && (confirmed != nil || certificateConfigured))
    }

    func tlsSource(of revision: Revision) -> TLSIdentityStatus.Certificate.Source {
        let managed = readManaged()
        if !managed.forced.isDisjoint(with: Self.tlsKeys) { return .managed }
        if revision.tlsManaged == true { return .retained }
        return .local
    }

    private static func hasRequiredValues(_ values: [String: CacheSettingValue]) -> Bool {
        [CacheSetting.jamfBaseURL, .jamfClientID, .allowedDownloadHosts]
            .allSatisfy { values[$0.rawValue] != nil }
    }

    @discardableResult
    private func stage(_ local: [String: CacheSettingValue], managed: Managed, state: inout State,
                       importing: Bool = false) throws -> UUID {
        guard managed.invalidListenerSettings.isEmpty else { throw CacheSettingsError.invalidValue }
        let desired = Self.resolve(local: local, managed: managed, confirmed: state.confirmed)
        let managedTLS = !managed.forced.isDisjoint(with: Self.tlsKeys) || (
            state.confirmed?.tlsManaged == true && Self.tlsKeys.allSatisfy { local[$0] == nil }
                && Self.tlsKeys.contains { desired[$0] != nil }
        )
        try Self.validate(desired, managed: managed)
        if !importing, let previous = state.confirmed {
            let changed = Set(previous.values.keys).union(desired.keys).filter { previous.values[$0] != desired[$0] }
            let liveKeys = MetricsInventoryPolicy.preferenceKeys.union(ObservabilityPolicy.preferenceKeys).union(MetricsWebhookPolicy.preferenceKeys).union([FillLimit.key])
            if changed.isSubset(of: liveKeys) {
                state.confirmed = Revision(id: previous.id, values: desired, tlsManaged: managedTLS,
                                           tlsValidUntil: previous.tlsValidUntil)
                state.local = local
                state.rejected = nil
                state.failure = nil
                state.importBackup = nil
                return previous.id
            }
        }
        let revision = Revision(values: desired, tlsManaged: managedTLS)
        let backup = importing ? ImportBackup(installed: revision.id, local: state.local, confirmed: state.confirmed) : nil
        let oldRoot = state.confirmed?.values[CacheSetting.cacheRoot.rawValue]
        let relocating = oldRoot != nil && oldRoot != desired[CacheSetting.cacheRoot.rawValue]
        state.pending = Pending(revision: revision, local: local, bootID: bootID,
                                deadline: Date().addingTimeInterval(relocating ? 1_800 : 40), importBackup: backup)
        state.failure = nil
        state.rejected = nil
        return revision.id
    }

    private static func validate(_ values: [String: CacheSettingValue], managed: Managed) throws {
        guard managed.invalidListenerSettings.isEmpty, MetricsWebhookPolicy.isValid(values),
              try PropertyListEncoder().encode(values).count <= CacheSettingsChange.maximumBytes else {
            throw CacheSettingsError.invalidValue
        }
        do { _ = try JamfCacheConfig.preferences(values) } catch { throw CacheSettingsError.invalidValue }
    }

    private func expire(_ state: inout State) {
        guard let pending = state.pending, pending.bootID != bootID || pending.deadline <= Date() else { return }
        state.rejected = pending.revision.values
        state.failure = .failed
        state.pending = nil
    }

    private func readManaged() -> Managed {
        let domain = storageDomain as CFString
        _ = CFPreferencesAppSynchronize(domain)
        var managed = Managed()
        for setting in CacheSetting.allCases where setting.isConfigurable {
            let key = setting.rawValue as CFString
            guard CFPreferencesAppValueIsForced(key, domain) else { continue }
            managed.forced.insert(setting.rawValue)
            if let raw = CFPreferencesCopyAppValue(key, domain), let value = Self.preferenceValue(raw, as: setting.kind) {
                managed.values[setting.rawValue] = value
            } else {
                managed.invalid.insert(setting.rawValue)
            }
        }
        let pauseKey = Self.gatewayPausedKey as CFString
        if CFPreferencesAppValueIsForced(pauseKey, domain) {
            managed.forced.insert(Self.gatewayPausedKey)
            if let raw = CFPreferencesCopyAppValue(pauseKey, domain),
               let value = Self.preferenceValue(raw, as: .boolean) {
                managed.values[Self.gatewayPausedKey] = value
            } else {
                managed.invalid.insert(Self.gatewayPausedKey)
            }
        }
        return managed
    }

    static func preferenceValue(_ value: CFPropertyList, as kind: CacheSettingValue.Kind) -> CacheSettingValue? {
        switch kind {
        case .string:
            return (value as? String).map(CacheSettingValue.string)
        case .strings:
            return (value as? [String]).map(CacheSettingValue.strings)
        case .boolean:
            guard CFGetTypeID(value) == CFBooleanGetTypeID(), let boolean = value as? Bool else { return nil }
            return .boolean(boolean)
        case .integer:
            guard CFGetTypeID(value) == CFNumberGetTypeID(), let number = value as? NSNumber,
                  let int = Int64(number.stringValue) else { return nil }
            return .integer(int)
        }
    }

    private func transaction<Result>(persist: Bool = true, _ update: (inout State) throws -> Result) throws -> Result {
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CacheSettingsError.persistence }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, (info.st_mode & 0o077) == 0, flock(fd, LOCK_EX) == 0 else {
            throw CacheSettingsError.persistence
        }

        let domain = storageDomain as CFString
        let user = systemWide ? kCFPreferencesAnyUser : kCFPreferencesCurrentUser
        let host = systemWide ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost
        guard CFPreferencesSynchronize(domain, user, host) else { throw CacheSettingsError.persistence }
        let previous = CFPreferencesCopyMultiple(PreferenceState.keys as CFArray, domain, user, host) as? [String: Any] ?? [:]
        let old = try PreferenceState.decode(previous)
        var state = old
        let result = try update(&state)
        if persist && (state != old || previous[PreferenceState.legacy] != nil) {
            let values = PreferenceState.encode(state)
            let removed = previous.keys.filter { values[$0] == nil }
            CFPreferencesSetMultiple(values as CFDictionary, removed as CFArray, domain, user, host)
            guard CFPreferencesSynchronize(domain, user, host) else {
                let added = values.keys.filter { previous[$0] == nil }
                CFPreferencesSetMultiple(previous as CFDictionary, added as CFArray, domain, user, host)
                _ = CFPreferencesSynchronize(domain, user, host)
                throw CacheSettingsError.persistence
            }
        }
        return result
    }
}
