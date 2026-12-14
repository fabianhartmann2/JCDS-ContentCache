import Foundation

public enum CacheSetting: String, Codable, CaseIterable, Identifiable, Sendable {
    case cacheRoot, listenAddress, listenPort, allowedPackageNames
    case tsoWorkaroundEnabled
    case minimumFreeBytes, maximumCacheBytes, maxConcurrentFills, fillQueueTimeoutSeconds, fillQueueMaxLength
    case jamfBaseURL, jamfClientID, jamfTokenPath, allowedDownloadHosts
    case gatewayHostname, tlsCertificateSHA256, tlsCertificateBundlePEMBase64, tlsSANs
    case logDetailMode, logRetentionDays
    case helperSocketPath, upstreamRetryAttempts, healthPath, readyPath, metricsPath, metricsFormat
    case metricsPackageInventory, metricsPackageInventoryMaxItems
    case metricsRetentionDays, metricsDebugMode
    case metricsSnapshotIntervalSeconds, metricsWebhookTimeoutSeconds, metricsWebhookMaxAttempts
    case metricsWebhookEnabled, metricsWebhookAllowedHosts, metricsWebhookAllowPrivateIPs
    case metricsWebhookAuthMode, metricsWebhookHMACSecretFile

    public var id: Self { self }

    public var isConfigurable: Bool {
        switch self {
        case .helperSocketPath, .healthPath, .readyPath, .metricsPath, .metricsFormat: false
        default: true
        }
    }

    public var kind: CacheSettingValue.Kind {
        switch self {
        case .listenPort, .minimumFreeBytes, .maximumCacheBytes, .maxConcurrentFills,
             .fillQueueTimeoutSeconds, .fillQueueMaxLength, .upstreamRetryAttempts, .logRetentionDays,
             .metricsPackageInventoryMaxItems, .metricsRetentionDays, .metricsSnapshotIntervalSeconds,
             .metricsWebhookTimeoutSeconds, .metricsWebhookMaxAttempts: .integer
        case .tsoWorkaroundEnabled, .metricsDebugMode, .metricsWebhookEnabled, .metricsWebhookAllowPrivateIPs: .boolean
        case .allowedPackageNames, .allowedDownloadHosts, .tlsSANs, .metricsWebhookAllowedHosts: .strings
        default: .string
        }
    }

    public static let defaultMinimumFreeBytes: Int64 = 30_000_000_000

    public var defaultValue: CacheSettingValue? {
        switch self {
        case .cacheRoot: .string("/Library/Application Support/ch.appfruit.JCDSCacher/Cache")
        case .listenAddress: .string("::")
        case .listenPort: .integer(8443)
        case .minimumFreeBytes: .integer(Self.defaultMinimumFreeBytes)
        case .maxConcurrentFills: .integer(Int64(FillLimit.defaultMaximum))
        case .fillQueueTimeoutSeconds: .integer(30)
        case .fillQueueMaxLength: .integer(0)
        case .upstreamRetryAttempts: .integer(5)
        case .allowedDownloadHosts: .strings([
            "d3vkdkwvc3vitl.cloudfront.net",
            "d1590uekmzbnci.cloudfront.net",
            "d2zt4v5bo59xg8.cloudfront.net",
            "d3zqyxnkgrm1p.cloudfront.net",
            "d1keoc0lihzxgs.cloudfront.net",
        ])
        case .jamfTokenPath: .string("/api/v1/oauth/token")
        case .healthPath: .string("/health")
        case .readyPath: .string("/ready")
        case .metricsPath: .string("/metrics")
        case .metricsFormat: .string("json")
        case .metricsPackageInventory: .string(MetricsInventoryMode.summary.rawValue)
        case .metricsPackageInventoryMaxItems: .integer(MetricsInventoryMode.maximumItems)
        case .logDetailMode: .string("minimal")
        case .logRetentionDays: .integer(14)
        case .metricsRetentionDays: .integer(30)
        case .metricsDebugMode, .tsoWorkaroundEnabled: .boolean(false)
        case .metricsSnapshotIntervalSeconds: .integer(60)
        case .metricsWebhookTimeoutSeconds: .integer(10)
        case .metricsWebhookMaxAttempts: .integer(3)
        case .metricsWebhookEnabled, .metricsWebhookAllowPrivateIPs: .boolean(false)
        case .metricsWebhookAuthMode: .string("none")
        default: nil
        }
    }

    public static var defaults: [String: CacheSettingValue] {
        Dictionary(uniqueKeysWithValues: allCases.compactMap { key in key.defaultValue.map { (key.rawValue, $0) } })
    }
}

public enum MetricsInventoryMode: String, CaseIterable, Sendable {
    case none, summary, full

    public static let maximumItems: Int64 = 5_000
}

public enum CacheSettingValue: Codable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case string, integer, strings, boolean }

    case string(String)
    case integer(Int64)
    case strings([String])
    case boolean(Bool)

    public var kind: Kind {
        switch self {
        case .string: .string
        case .integer: .integer
        case .strings: .strings
        case .boolean: .boolean
        }
    }

    public var string: String? {
        if case .string(let value) = self { value } else { nil }
    }

    public var integer: Int64? {
        if case .integer(let value) = self { value } else { nil }
    }

    public var boolean: Bool? {
        if case .boolean(let value) = self { value } else { nil }
    }

    public var strings: [String]? {
        if case .strings(let value) = self { value } else { nil }
    }
}

public struct GatewayPausePolicy: Codable, Equatable, Sendable {
    public let localPaused: Bool
    public let isManaged: Bool
    public let managedPaused: Bool?

    public init(localPaused: Bool, isManaged: Bool, managedPaused: Bool?) {
        self.localPaused = localPaused
        self.isManaged = isManaged
        self.managedPaused = managedPaused
    }

    public var isPaused: Bool { isManaged ? managedPaused == true : localPaused }
}

public struct CacheSettingsSnapshot: Codable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case unconfigured, applying, active, invalidProfile, failed
    }

    public enum CredentialSource: String, Codable, Sendable {
        case systemKeychain, managed, unavailable
    }

    public let local: [String: CacheSettingValue]
    public let managed: [String: CacheSettingValue]
    public let forced: Set<String>
    public let active: [String: CacheSettingValue]
    public let phase: Phase
    public let credentialSource: CredentialSource
    public let credentialIsManaged: Bool?
    public let webhookURLConfigured: Bool?
    public let invalidKeys: Set<String>
    public let systemTSOEnabled: Bool?
    public let gatewayPause: GatewayPausePolicy?

    public init(local: [String: CacheSettingValue], managed: [String: CacheSettingValue], forced: Set<String>,
                active: [String: CacheSettingValue], phase: Phase, credentialSource: CredentialSource,
                invalidKeys: Set<String> = [], credentialIsManaged: Bool? = nil, webhookURLConfigured: Bool? = nil,
                systemTSOEnabled: Bool? = nil, gatewayPause: GatewayPausePolicy? = nil) {
        self.local = local
        self.managed = managed
        self.forced = forced
        self.active = active
        self.phase = phase
        self.credentialSource = credentialSource
        self.credentialIsManaged = credentialIsManaged
        self.webhookURLConfigured = webhookURLConfigured
        self.invalidKeys = invalidKeys
        self.systemTSOEnabled = systemTSOEnabled
        self.gatewayPause = gatewayPause
    }
}

public struct CacheSettingsChange: Codable, Sendable {
    public static let maximumBytes = 131_072
    public static let gatewayPausedKey = "gatewayPaused"
    public static let webhookURLKey = "metricsWebhookURL"
    public static let maximumWebhookURLBytes = 16_384
    public let webhookURL: String?
    public let gatewayPaused: Bool?
    public let expectedLocal: [String: CacheSettingValue]
    public let values: [String: CacheSettingValue]
    public let removed: Set<String>

    public init(expectedLocal: [String: CacheSettingValue], values: [String: CacheSettingValue], removed: Set<String>,
                webhookURL: String? = nil, gatewayPaused: Bool? = nil) {
        self.webhookURL = webhookURL
        self.gatewayPaused = gatewayPaused
        self.expectedLocal = expectedLocal
        self.values = values
        self.removed = removed
    }
}

public enum CacheSettingsError: String, Error, LocalizedError, Codable, Sendable {
    case invalidValue, managed, unauthorized, cancelled, unavailable, persistence, conflict, applying, activation, folderRepair, csr

    public var errorDescription: String? {
        switch self {
        case .invalidValue: "Prüfe die Einstellungen. Der Dienst hat einen ungültigen Wert erhalten."
        case .managed: "Ein bearbeitetes Feld wird durch ein Konfigurationsprofil erzwungen."
        case .unauthorized: "Die Administrator-Freigabe wurde verweigert."
        case .cancelled: "Die Administrator-Freigabe wurde abgebrochen."
        case .unavailable: "Der Einstellungsdienst ist nicht erreichbar."
        case .persistence: "Der Helper konnte die Einstellungen nicht speichern."
        case .conflict: "Die lokalen Einstellungen haben sich geändert. Lade sie neu und prüfe deinen Entwurf."
        case .applying: "Gateway und Helper übernehmen gerade eine Konfiguration."
        case .folderRepair: "Die Ordnerberechtigungen konnten nicht sicher repariert werden."
        case .csr: "Der CSR konnte nicht erzeugt werden. Prüfe die TLS-Namen und den Systemschlüsselbund."
        case .activation: "Die Konfiguration konnte nicht aktiviert werden. Der letzte gültige Stand bleibt aktiv."
        }
    }
}


public enum JamfAuthenticationResult: String, Codable, Sendable {
    case authenticated, configuration, credentials, timeout, unavailable, invalidResponse
}


public struct CacheFolderIssue: Error, Codable, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable {
        case permissions, ownership, accessDenied
    }

    public let path: String
    public let reason: Reason
    public let repairable: Bool

    public init(path: String, reason: Reason, repairable: Bool = false) {
        self.path = path
        self.reason = reason
        self.repairable = repairable
    }
}
