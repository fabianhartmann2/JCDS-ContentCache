import Foundation
import OSLog
import PlatformIPC
import Synchronization

struct MetricsInventoryPolicy: Equatable, Sendable {
    let mode: MetricsInventoryMode
    let itemLimit: Int

    static let standard = Self(mode: .summary, itemLimit: Int(MetricsInventoryMode.maximumItems))
    static let preferenceKeys: Set<String> = [CacheSetting.metricsPackageInventory.rawValue,
                                              CacheSetting.metricsPackageInventoryMaxItems.rawValue]

    init(mode: MetricsInventoryMode, itemLimit: Int) {
        self.mode = mode
        self.itemLimit = itemLimit
    }

    init?(values: [String: CacheSettingValue]) {
        let modeKey = CacheSetting.metricsPackageInventory
        let limitKey = CacheSetting.metricsPackageInventoryMaxItems
        guard let raw = (values[modeKey.rawValue] ?? modeKey.defaultValue)?.string, let mode = MetricsInventoryMode(rawValue: raw),
              let limit = (values[limitKey.rawValue] ?? limitKey.defaultValue)?.integer,
              (1...MetricsInventoryMode.maximumItems).contains(limit) else { return nil }
        self.init(mode: mode, itemLimit: Int(limit))
    }

    // A change to an unused limit does not invalidate an aggregate snapshot.
    var reportPolicy: Self { mode == .full ? self : .init(mode: mode, itemLimit: Self.standard.itemLimit) }
}

/// The versioned monitoring snapshot. Dates are RFC 3339 and
/// request counters describe the last completed reporting window.
struct MetricsSnapshot: Encodable {
    let schemaVersion = 1
    let eventID: String
    let sequence: UInt64
    let observedAt: Date
    let instance: Instance
    let health: Health
    let tls: TLS
    let storage: Storage
    let cache: Inventory
    let traffic: Traffic
    let cleanup: Cleanup
    let reporter: Reporter

    struct Instance: Encodable {
        let name = "JCDS Cacher"
        let uuid: String
        let fqdn: String
        let version: String
        let commit: String
        let uptimeSeconds: Int64
    }

    struct Health: Encodable {
        let ready: Bool
        var gatewayStatus: Int { ready ? 200 : 503 }
        let checkedAt: Date

        enum CodingKeys: String, CodingKey { case ready, gatewayStatus, checkedAt }

        func encode(to encoder: Encoder) throws {
            var output = encoder.container(keyedBy: CodingKeys.self)
            try output.encode(ready, forKey: .ready)
            try output.encode(gatewayStatus, forKey: .gatewayStatus)
            try output.encode(checkedAt, forKey: .checkedAt)
        }
    }

    struct TLS: Encodable {
        let subject: String?
        let notAfter: Date?
        let remainingSeconds: Int64
        let remainingDays: Int64
        let expiryStatus: String

        init(_ certificate: TLSIdentityStatus.Certificate?, now: Date) {
            subject = certificate?.subject
            notAfter = certificate?.validUntil
            guard let remaining = notAfter?.timeIntervalSince(now) else {
                remainingSeconds = 0
                remainingDays = 0
                expiryStatus = "unknown"
                return
            }
            remainingSeconds = Int64(remaining)
            remainingDays = Int64(floor(remaining / 86_400))
            switch remaining {
            case ...0: expiryStatus = "expired"
            case ...1_209_600: expiryStatus = "critical"
            case ...2_592_000: expiryStatus = "warning"
            default: expiryStatus = "ok"
            }
        }
    }

    struct Storage: Encodable {
        let totalBytes: Int64
        let availableBytes: Int64
        let freePercent: Double
        let pressure: Bool
        let cleanupTriggerPercent: Double
        let cleanupTargetPercent: Double

        init(total: Int64, available: Int64, minimum: Int64) {
            totalBytes = total
            availableBytes = available
            freePercent = (1_000 * Double(available) / Double(total)).rounded() / 10
            pressure = available < minimum
            cleanupTriggerPercent = 100 * Double(minimum) / Double(total)
            cleanupTargetPercent = cleanupTriggerPercent
        }
    }

    struct Inventory: Encodable, Sendable {
        var packageCount = 0
        var packageBytes: Int64 = 0
        var temporaryCount = 0
        var temporaryBytes: Int64 = 0
        var indexEntries = 0
        var unindexedEntries = 0
        var unsafeEntries = 0
        let inventoryMode: String
        var inventoryTotal: Int?
        var inventoryReturned: Int?
        var inventoryTruncated: Bool?
        var packages: [Package]?

        struct Package: Encodable, Sendable {
            let filename: String
            let sizeBytes: Int64
            let lastAccessAt: Date
        }
    }

    struct Traffic: Encodable {
        let windowSeconds: Int64
        let counters: TrafficCounters

        enum CodingKeys: String, CodingKey {
            case windowSeconds, requests, localHits, jcdsFills, inflightFollowers, hitRatio, bytesServed, bytesDownloaded
            case requestSecondsTotal, requestSecondsAverage, requestSecondsMax
            case status2xx = "status_2xx", status4xx = "status_4xx", status5xx = "status_5xx"
            case rangeRequests, failures
        }

        func encode(to encoder: Encoder) throws {
            var output = encoder.container(keyedBy: CodingKeys.self)
            try output.encode(windowSeconds, forKey: .windowSeconds)
            try output.encode(counters.requests, forKey: .requests)
            try output.encode(counters.localHits, forKey: .localHits)
            try output.encode(counters.jcdsFills, forKey: .jcdsFills)
            try output.encode(counters.inflightFollowers, forKey: .inflightFollowers)
            try output.encode(counters.hitRatio, forKey: .hitRatio)
            try output.encode(counters.bytesServed, forKey: .bytesServed)
            try output.encode(counters.bytesDownloaded, forKey: .bytesDownloaded)
            try output.encode(counters.requestSecondsTotal, forKey: .requestSecondsTotal)
            try output.encode(counters.requestSecondsAverage, forKey: .requestSecondsAverage)
            try output.encode(counters.requestSecondsMax, forKey: .requestSecondsMax)
            try output.encode(counters.status2xx, forKey: .status2xx)
            try output.encode(counters.status4xx, forKey: .status4xx)
            try output.encode(counters.status5xx, forKey: .status5xx)
            try output.encode(counters.rangeRequests, forKey: .rangeRequests)
            try output.encode(counters.failures, forKey: .failures)
        }
    }

    struct Cleanup: Encodable {
        // Native eviction is driven by the configured space reservation and quota.
        let retentionSeconds = 0
        let lastResult: String
        let lastCompletedAt: Date?
        let removedFilesTotal: Int
        let removedBytesTotal: Int64

        init(_ value: CleanupMetrics) {
            lastResult = value.lastResult
            lastCompletedAt = value.lastCompletedAt
            removedFilesTotal = value.removedFilesTotal
            removedBytesTotal = value.removedBytesTotal
        }
    }

    struct Reporter: Encodable {
        static let disabled = Self(webhookEnabled: false, previousDeliverySucceeded: false, consecutiveFailures: 0)
        let webhookEnabled: Bool
        let previousDeliverySucceeded: Bool
        let consecutiveFailures: Int
    }
}

final class GatewayMetrics: Sendable {
    struct Report: Sendable {
        let eventID: String
        let body: Data
        let inventoryPolicy: MetricsInventoryPolicy
    }

    let traffic: GatewayTraffic
    private let started = ContinuousClock.now
    private let latest = Mutex<Report?>(nil)
    private let store: CacheStore
    private let instanceID: UUID
    private let fqdn: String
    private let version: String
    private let commit: String
    private let certificate: TLSIdentityStatus.Certificate?
    private let readInventoryPolicy: @Sendable () -> MetricsInventoryPolicy?
    private let logger = Logger(subsystem: "ch.appfruit.jcds-cache.platform", category: "metrics")

    init(store: CacheStore, identityDirectory: String?, address: String, hostname: String? = nil, certificate: TLSIdentityStatus.Certificate?,
         readInventoryPolicy: @escaping @Sendable () -> MetricsInventoryPolicy? = { .standard },
         observations: ObservabilityStore? = nil, readDebug: @escaping @Sendable () -> Bool = { false }) {
        traffic = GatewayTraffic(observations: observations, readDebug: readDebug)
        self.store = store
        self.certificate = certificate
        self.readInventoryPolicy = readInventoryPolicy
        fqdn = hostname ?? certificate?.dnsNames.first { $0 != "localhost" } ?? address
        version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        commit = Bundle.main.object(forInfoDictionaryKey: "JCDSSourceRevision") as? String ?? "unknown"
        if let persisted = try? store.metricsInstanceID(directory: identityDirectory ?? store.root) {
            instanceID = persisted
        } else {
            instanceID = UUID()
            logger.error("Metrics instance identity could not be persisted")
        }
    }

    var inventoryPolicy: MetricsInventoryPolicy? { readInventoryPolicy()?.reportPolicy }

    var report: Report? {
        guard let policy = inventoryPolicy else { return nil }
        return latest.withLock { report in
            // Never serve a cached list after full inventory has been disabled
            // or its limit has been reduced.
            guard report?.inventoryPolicy == policy else { return nil }
            return report
        }
    }

    // Called by the gateway's single periodic monitoring task.
    @discardableResult
    func collect(status: CacheOperationalStatus, cleanup: CleanupMetrics, sequence: UInt64,
                 inventoryPolicy: MetricsInventoryPolicy, reporter: MetricsSnapshot.Reporter = .disabled) -> Report? {
        do {
            let space = try store.volumeSpace()
            let inventory = try store.metricsInventory(policy: inventoryPolicy)
            let now = Date()
            let eventID = UUID().uuidString.lowercased()
            let snapshot = MetricsSnapshot(
                eventID: eventID, sequence: sequence, observedAt: now,
                instance: .init(uuid: instanceID.uuidString.lowercased(), fqdn: fqdn, version: version, commit: commit,
                                uptimeSeconds: started.duration(to: .now).components.seconds),
                health: .init(ready: status.ready, checkedAt: now),
                tls: .init(certificate, now: now),
                storage: .init(total: space.total, available: space.available, minimum: status.minimumFreeBytes),
                cache: inventory, traffic: traffic.takeWindow(at: now), cleanup: .init(cleanup), reporter: reporter)
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            encoder.dateEncodingStrategy = .iso8601
            let body = try encoder.encode(snapshot)
            let report = Report(eventID: eventID, body: body, inventoryPolicy: inventoryPolicy)
            latest.withLock { $0 = report }
            return report
        } catch {
            logger.error("Could not collect metrics snapshot")
            return nil
        }
    }
}
