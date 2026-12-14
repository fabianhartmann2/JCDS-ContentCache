import CoreFoundation
import Foundation
import PlatformIPC
import Testing
@testable import CacheTransfer

struct CachePreferencesTests {
    @Test func cacheDefaultsAndFixedMonitoringSurviveExistingPreferences() throws {
        let configured: [String: CacheSettingValue] = [
            "jamfBaseURL": .string("https://tenant.example"), "jamfClientID": .string("fixture"),
            "readyPath": .string("/old-ready"), "helperSocketPath": .string("/old/control.sock"),
            "gatewayHostname": .string("CACHE.example"), "tlsSANs": .strings(["alias.example"])
        ]
        let values = CachePreferences.resolve(local: configured, managed: .init())
        let config = try JamfCacheConfig.preferences(values)
        #expect(config.cacheRoot == "/Library/Application Support/ch.appfruit.JCDSCacher/Cache")
        #expect(config.listenAddress == "::")
        #expect(config.cachePolicy.minimumFreeBytes == 30_000_000_000)
        #expect(config.readyPath == "/ready")
        #expect(config.helperSocketPath == nil)
        #expect(config.upstreamRetryAttempts == 5)
        #expect(config.cachePolicy.maxConcurrentFills == 10)
        #expect(config.gatewayHostname == "cache.example")
        #expect(JamfCacheConfig.gatewayDNSNames(values) == ["alias.example", "cache.example"])
        #expect(config.connection.downloadPolicy.allows(try #require(URL(string: "https://d1590uekmzbnci.cloudfront.net/object"))))
    }

    @Test func legacyLocalPackageListIsIgnoredAndMDMCanStillScopeTheCatalog() {
        let key = CacheSetting.allowedPackageNames.rawValue
        let local: [String: CacheSettingValue] = [key: .strings(["Old.pkg"])]
        #expect(CachePreferences.resolve(local: local, managed: .init())[key] == nil)
        let managed = CachePreferences.Managed(values: [key: .strings(["Pilot.pkg"])], forced: [key])
        #expect(CachePreferences.resolve(local: local, managed: managed)[key] == .strings(["Pilot.pkg"]))
    }

    @Test func explicitListenAddressOverridesWildcardDefault() {
        let key = CacheSetting.listenAddress.rawValue
        let local: [String: CacheSettingValue] = [key: .string("127.0.0.1")]
        #expect(CachePreferences.resolve(local: local, managed: .init())[key] == .string("127.0.0.1"))
        let managed = CachePreferences.Managed(values: [key: .string("192.0.2.10")], forced: [key])
        #expect(CachePreferences.resolve(local: local, managed: managed)[key] == .string("192.0.2.10"))
    }

    @Test func localValuesCanBeSavedBeforeTLSAndJamfAreConfigured() throws {
        try withStore { store, reopened, _ in
            let local: [String: CacheSettingValue] = [FillLimit.key: .integer(3)]
            try store.save(.init(expectedLocal: [:], values: local, removed: []))
            let saved = try reopened.snapshot(credentialSource: .unavailable)
            #expect(saved.phase == .unconfigured)
            #expect(saved.local == local)
            #expect(saved.active.isEmpty)
            #expect(try reopened.selectedRevision() == nil)

            try reopened.save(.init(expectedLocal: local, values: Self.valid, removed: []))
            try reopened.refreshManaged(approvedTLS: reopened.tlsCandidate())
            let candidate = try #require(try store.selectedRevision())
            #expect(candidate.values[FillLimit.key] == .integer(3))
            #expect(!reopened.canServe(candidate.id))
        }
    }

    @Test func legacyLocalValuesMigrateToNativePreferenceKeys() throws {
        try withStore { store, reopened, domain in
            let old = CachePreferences.State(local: [
                "listenPort": .integer(9443),
                "allowedPackageNames": .strings(["Example.pkg"]),
                "listenAddress": .string("127.0.0.1")
            ], migrated: true)
            let raw = try PropertyListEncoder().encode(old)
            CFPreferencesSetValue(PreferenceState.legacy as CFString, raw as CFData, domain as CFString,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            #expect(CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
            let config = try store.snapshot(credentialSource: .unavailable)
            #expect(config.local == old.local)

            let persisted = CFPreferencesCopyMultiple(
                ["listenPort", "allowedPackageNames", "listenAddress", PreferenceState.legacy] as CFArray,
                domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost
            ) as? [String: Any]
            #expect(persisted?["listenPort"] as? Int == 9443)
            #expect(persisted?["allowedPackageNames"] as? [String] == ["Example.pkg"])
            #expect(persisted?["listenAddress"] as? String == "127.0.0.1")
            #expect(persisted?[PreferenceState.legacy] == nil)
            #expect(try reopened.snapshot(credentialSource: .unavailable).local == old.local)
        }
    }

    @Test func signedWebhookURLStaysOutsidePreferencesAndXPCStatus() throws {
        try withStore { store, reopened, domain in
            let url = "https://receiver.example/workflows?sig=fixture-secret"
            try store.save(.init(expectedLocal: [:], values: [:], removed: [], webhookURL: url))
            let snapshot = try reopened.snapshot(credentialSource: .unavailable)
            #expect(snapshot.webhookURLConfigured == true)
            #expect(!String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("fixture-secret"))
            let persisted = CFPreferencesCopyValue(CacheSettingsChange.webhookURLKey as CFString, domain as CFString,
                                                   kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            #expect(persisted == nil)
            try store.save(.init(expectedLocal: [:], values: [:], removed: [], webhookURL: ""))
            #expect(try reopened.snapshot(credentialSource: .unavailable).webhookURLConfigured == false)
        }
    }

    @Test func keepsTheLastManagedCertificateUntilItExpires() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let key = CacheSetting.tlsCertificateBundlePEMBase64.rawValue
        let certificateValue: CacheSettingValue = .string("managed-certificate")
        let active = CachePreferences.Revision(values: [key: certificateValue], tlsManaged: true,
                                               tlsValidUntil: now.addingTimeInterval(60))
        #expect(CachePreferences.resolve(local: [:], managed: .init(), confirmed: active, at: now)[key] == certificateValue)
        #expect(CachePreferences.resolve(local: [:], managed: .init(), confirmed: active, at: now.addingTimeInterval(61))[key] == nil)
        let replacement = CachePreferences.Managed(values: [key: .string("new-certificate")], forced: [key])
        #expect(CachePreferences.resolve(local: [:], managed: replacement, confirmed: active, at: now)[key] == .string("new-certificate"))
    }

    @Test func setsTheSecretThroughTheKeychainWriterWithoutCreatingAPreference() throws {
        try withStore { store, second, _ in
            let secret = Data("fixture-secret".utf8)
            try store.saveJamfSecret(secret, account: "fixture-client") { data, account in
                #expect(data == secret)
                #expect(account == "fixture-client")
            }
            let snapshot = try second.snapshot(credentialSource: .unavailable)
            #expect(snapshot.local.isEmpty)
        }
    }

    @Test func stagesBothServicesBeforeReleasingTrafficAndPersistsConfirmation() throws {
        try withStore { store, second, _ in
            try store.save(.init(expectedLocal: [:], values: Self.valid, removed: []))
            try store.refreshManaged(approvedTLS: store.tlsCandidate())
            let revision = try #require(try store.selectedRevision())
            #expect(try store.snapshot(credentialSource: .unavailable).phase == .applying)
            #expect(!store.canServe(revision.id))
            try store.ready(.helper, revision: revision.id)
            #expect(!second.canServe(revision.id))
            try second.ready(.gateway, revision: revision.id)
            #expect(store.canServe(revision.id))
            #expect(try second.snapshot(credentialSource: .unavailable).local == Self.valid)
            #expect(try second.snapshot(credentialSource: .unavailable).active[CacheSetting.listenPort.rawValue] == .integer(8443))
        }
    }

    @Test func packageManagementUsesOnlyTheConfirmedCacheDirectory() throws {
        try withStore { store, second, _ in
            _ = try activate(store, local: Self.valid)
            let activeRoot = try store.withActiveCacheRoot { $0 }
            let root = "/Library/Application Support/jcds-package-test"
            try second.save(.init(expectedLocal: Self.valid, values: [CacheSetting.cacheRoot.rawValue: .string(root)], removed: []))
            #expect(throws: CachedPackageError.applying) { try store.withActiveCacheRoot { $0 } }
            let pending = try #require(try second.selectedRevision())
            second.reject(pending.id)
            #expect(try store.withActiveCacheRoot { $0 } == activeRoot)
        }
    }

    @Test func rejectedCandidateRestoresWholePreviousConfiguration() throws {
        try withStore { store, second, _ in
            let previous = try activate(store, local: Self.valid)
            let change = CacheSettingsChange(expectedLocal: Self.valid, values: ["listenPort": .integer(9443)], removed: [])
            try second.save(change)
            let candidate = try #require(try store.selectedRevision())
            #expect(candidate.id != previous.id)
            try store.ready(.helper, revision: candidate.id)
            second.reject(candidate.id)
            let settings = try store.snapshot(credentialSource: .unavailable)
            #expect(settings.phase == .failed)
            #expect(settings.active == previous.values)
            #expect(settings.local == Self.valid)
            #expect(store.canServe(previous.id))
            #expect(!store.canServe(candidate.id))
        }
    }

    @Test func fillOnlyChangesKeepListenerRevisionAndStaleEditsFail() throws {
        try withStore { store, second, _ in
            let previous = try activate(store, local: Self.valid)
            let values = [FillLimit.key: CacheSettingValue.integer(3)]
            try store.save(.init(expectedLocal: Self.valid, values: values, removed: []))
            #expect(try second.selectedRevision()?.id == previous.id)
            #expect(second.effectiveFillLimit(previous.id) == 3)
            #expect(throws: CacheSettingsError.conflict) {
                try second.save(.init(expectedLocal: Self.valid, values: ["listenPort": .integer(9443)], removed: []))
            }
            #expect(throws: CacheSettingsError.invalidValue) {
                try store.save(.init(expectedLocal: Self.valid.merging(values) { _, new in new },
                                     values: ["listenPort": .integer(70_000)], removed: []))
            }
            #expect(throws: CacheSettingsError.invalidValue) {
                try store.save(.init(expectedLocal: Self.valid.merging(values) { _, new in new },
                                     values: ["maximumCacheBytes": .string("100")], removed: []))
            }
            #expect(second.canServe(previous.id))
        }
    }

    @Test func prefsHonorManagedPrecedenceAndPreserveLocalValue() {
        let local = [FillLimit.key: CacheSettingValue.integer(3)]
        let profile = CachePreferences.Managed(values: [FillLimit.key: .integer(5)], forced: [FillLimit.key])
        #expect(CachePreferences.resolve(local: local, managed: profile)[FillLimit.key] == .integer(5))
        #expect(CachePreferences.resolve(local: local, managed: .init())[FillLimit.key] == .integer(3))
        #expect(CachePreferences.preferenceValue(kCFBooleanTrue, as: .integer) == nil)
        #expect(CachePreferences.preferenceValue(5 as NSNumber, as: .integer) == .integer(5))
    }

    @Test func inventoryPreferencesAreLiveAndManagedKeysTakePrecedence() throws {
        let mode = CacheSetting.metricsPackageInventory.rawValue
        let limit = CacheSetting.metricsPackageInventoryMaxItems.rawValue
        let local: [String: CacheSettingValue] = [mode: .string("full"), limit: .integer(25)]
        try withStore { store, second, domain in
            let active = try activate(store, local: Self.valid)
            #expect(second.effectiveMetricsInventory(active.id) == .standard)
            try second.save(.init(expectedLocal: Self.valid, values: local, removed: []))
            #expect(try store.selectedRevision()?.id == active.id)
            #expect(store.effectiveMetricsInventory(active.id) == .init(mode: .full, itemLimit: 25))
            let raw = CFPreferencesCopyMultiple([mode, limit] as CFArray, domain as CFString,
                                                kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any]
            #expect(raw?[mode] as? String == "full")
            #expect(raw?[limit] as? Int == 25)
        }

        let profile = CachePreferences.Managed(values: [mode: .string("summary"), limit: .integer(12)], forced: [mode, limit])
        let resolved = CachePreferences.resolve(local: local, managed: profile)
        #expect(MetricsInventoryPolicy(values: resolved) == .init(mode: .summary, itemLimit: 12))
        #expect(MetricsInventoryPolicy(values: CachePreferences.resolve(local: local, managed: .init())) ==
                .init(mode: .full, itemLimit: 25))
        #expect(MetricsInventoryPolicy(values: [mode: .string("invalid")]) == nil)
        #expect(MetricsInventoryPolicy(values: [limit: .integer(5_001)]) == nil)
        #expect(MetricsInventoryPolicy(values: [:]) == .standard)
    }

    @Test func bootChangeRollsBackAnUnconfirmedRevision() throws {
        try withStore { store, second, domain in
            let previous = try activate(store, local: Self.valid)
            try store.save(.init(expectedLocal: Self.valid, values: ["listenPort": .integer(9443)], removed: []))
            let pending = try #require(try store.selectedRevision())
            #expect(pending.id != previous.id)
            let rebooted = CachePreferences(supportDirectory: second.supportDirectory, bootID: "next",
                                            storageDomain: domain, systemWide: false)
            #expect(try rebooted.selectedRevision()?.id == previous.id)
            #expect(rebooted.canServe(previous.id))
        }
    }

    @Test func waitsForTLSPreflightWithoutReplacingTheServingRevision() throws {
        try withStore { store, second, _ in
            let hostname = CacheSetting.gatewayHostname.rawValue
            let sans = CacheSetting.tlsSANs.rawValue
            let configured = Self.valid.merging([hostname: .string("old.example.invalid")]) { _, new in new }
            let old = try activate(store, local: configured)
            try store.save(.init(expectedLocal: configured, values: [hostname: .string("new.example.invalid")], removed: []))
            try second.refreshManaged()
            #expect(try second.selectedRevision()?.id == old.id)
            #expect(second.canServe(old.id))
            let requested = try second.tlsCandidate()
            #expect(requested.requiresPreflight)
            #expect(requested.activeHostname == "old.example.invalid")
            #expect(requested.values[hostname] == .string("new.example.invalid"))

            let saved = try store.snapshot(credentialSource: .unavailable).local
            try store.save(.init(expectedLocal: saved, values: [sans: .strings(["alias.example.invalid"])], removed: []))
            try store.refreshManaged(approvedTLS: requested)
            #expect(try second.selectedRevision()?.id == old.id)
            try store.refreshManaged(approvedTLS: store.tlsCandidate())
            let next = try #require(try second.selectedRevision())
            #expect(next.id != old.id)
            #expect(next.values[sans] == .strings(["alias.example.invalid"]))
        }
    }

    @Test func gatewayPauseHonorsForcedTrueAndFalse() {
        #expect(!GatewayPausePolicy(localPaused: false, isManaged: false, managedPaused: nil).isPaused)
        #expect(GatewayPausePolicy(localPaused: true, isManaged: false, managedPaused: nil).isPaused)
        #expect(GatewayPausePolicy(localPaused: false, isManaged: true, managedPaused: true).isPaused)
        #expect(!GatewayPausePolicy(localPaused: true, isManaged: true, managedPaused: false).isPaused)
    }

    @Test func localGatewayPausePersistsIndependentlyOfTheActiveRevision() throws {
        try withStore { store, reopened, domain in
            let key = CachePreferences.gatewayPausedKey
            let revision = try activate(store, local: Self.valid)
            #expect(!store.gatewayIsPaused())
            try store.save(.init(expectedLocal: [:], values: [:], removed: [], gatewayPaused: true))

            #expect(reopened.gatewayIsPaused())
            #expect(UserDefaults.standard.persistentDomain(forName: domain)?[key] as? Bool == true)
            let snapshot = try reopened.snapshot(credentialSource: .unavailable)
            #expect(snapshot.gatewayPause?.isPaused == true)
            #expect(snapshot.active[key] == nil)
            #expect(try reopened.selectedRevision()?.id == revision.id)
            #expect(throws: CacheSettingsError.managed) {
                try store.saveLocalGatewayPause(false, managed: .init(values: [key: .boolean(false)], forced: [key]))
            }
            #expect(reopened.gatewayIsPaused())
            #expect(throws: CacheSettingsError.invalidValue) {
                try reopened.save(.init(expectedLocal: [:], values: [key: .boolean(false)], removed: [], gatewayPaused: false))
            }

            try reopened.save(.init(expectedLocal: [:], values: [:], removed: [], gatewayPaused: false))
            #expect(!store.gatewayIsPaused())
            #expect(try store.selectedRevision()?.id == revision.id)
            #expect(try store.snapshot(credentialSource: .unavailable).gatewayPause?.isPaused == false)
        }
    }

    @Test func tsoWorkaroundPreferenceDoesNotChangeTheActiveCacheRevision() throws {
        try withStore { store, reopened, _ in
            let key = CacheSetting.tsoWorkaroundEnabled.rawValue
            let revision = try activate(store, local: Self.valid)
            #expect(try !reopened.tsoWorkaroundEnabled())

            let values: [String: CacheSettingValue] = [key: .boolean(true)]
            try store.save(.init(expectedLocal: Self.valid, values: values, removed: []))
            #expect(try reopened.tsoWorkaroundEnabled())
            #expect(try reopened.selectedRevision()?.id == revision.id)
            #expect(try reopened.snapshot(credentialSource: .unavailable).local[key] == .boolean(true))

            try reopened.save(.init(expectedLocal: Self.valid.merging(values) { _, new in new },
                                    values: [:], removed: [key]))
            #expect(try !store.tsoWorkaroundEnabled())
            #expect(try store.selectedRevision()?.id == revision.id)
        }
    }

    @Test func forcedTSOWorkaroundBooleanOverridesLocalPreference() {
        let key = CacheSetting.tsoWorkaroundEnabled.rawValue
        let enabled: [String: CacheSettingValue] = [key: .boolean(true)]
        let disabled: [String: CacheSettingValue] = [key: .boolean(false)]

        #expect(!CachePreferences.tsoWorkaroundEnabled(local: [:], managed: .init()))
        #expect(CachePreferences.tsoWorkaroundEnabled(local: enabled, managed: .init()))
        #expect(!CachePreferences.tsoWorkaroundEnabled(local: enabled, managed: .init(values: disabled, forced: [key])))
        #expect(CachePreferences.tsoWorkaroundEnabled(local: disabled, managed: .init(values: enabled, forced: [key])))
        let malformed = CachePreferences.Managed(forced: [key], invalid: [key])
        #expect(!CachePreferences.tsoWorkaroundEnabled(local: enabled, managed: malformed))
        #expect(malformed.invalidListenerSettings.isEmpty)
    }

    private static let valid: [String: CacheSettingValue] = [
        "jamfBaseURL": .string("https://test.example.invalid"),
        "jamfClientID": .string("acceptance"),
        "allowedDownloadHosts": .strings(["assets.example.invalid"]),
        "tlsCertificateSHA256": .string(String(repeating: "a", count: 64))
    ]

    private func activate(_ store: CachePreferences, local: [String: CacheSettingValue]) throws -> CachePreferences.Revision {
        try store.save(.init(expectedLocal: [:], values: local, removed: []))
        try store.refreshManaged(approvedTLS: store.tlsCandidate())
        let revision = try #require(try store.selectedRevision())
        try store.ready(.helper, revision: revision.id)
        try store.ready(.gateway, revision: revision.id)
        return revision
    }

    private func withStore(_ body: (CachePreferences, CachePreferences, String) throws -> Void) throws {
        let domain = "ch.appfruit.JCDSAssetCache.Tests." + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer {
            UserDefaults.standard.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = CachePreferences(supportDirectory: directory.path, bootID: "first", storageDomain: domain, systemWide: false)
        let second = CachePreferences(supportDirectory: directory.path, bootID: "first", storageDomain: domain, systemWide: false)
        try body(store, second, domain)
    }
}
