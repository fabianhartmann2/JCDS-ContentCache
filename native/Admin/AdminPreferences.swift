import Foundation
import Observation
import PlatformIPC

enum PreferencePane: String, CaseIterable, Identifiable {
    case network = "Netzwerk"
    case cache = "Cache"
    case jamf = "Jamf"
    case tls = "TLS"
    case webhook = "Webhook"
    case diagnostics = "Diagnose"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .network: "network"
        case .cache: "internaldrive"
        case .jamf: "shippingbox"
        case .tls: "lock.shield"
        case .webhook: "arrow.up.right.square"
        case .diagnostics: "stethoscope"
        }
    }

    var groups: [PreferenceGroup] {
        switch self {
        case .network: [
            .init("Gateway", [.listenAddress, .listenPort]),
            .init("Kompatibilität", [.tsoWorkaroundEnabled])
        ]
        case .cache: [
            .init("Speicher", [.cacheRoot, .minimumFreeBytes, .maximumCacheBytes]),
            .init("Fills und Warteschlange", [.maxConcurrentFills, .fillQueueTimeoutSeconds, .fillQueueMaxLength])
        ]
        case .jamf: [.init("Jamf Pro", [.jamfBaseURL, .jamfClientID, .jamfTokenPath]),
                     .init("Downloads", [.allowedDownloadHosts, .upstreamRetryAttempts])]
        case .tls: [.init("Zertifikatsidentität", [.gatewayHostname, .tlsCertificateSHA256, .tlsSANs, .tlsCertificateBundlePEMBase64])]
        case .webhook: [
            .init("Versand", [.metricsWebhookEnabled, .metricsWebhookAllowedHosts, .metricsWebhookAllowPrivateIPs,
                              .metricsWebhookAuthMode, .metricsWebhookHMACSecretFile, .metricsWebhookTimeoutSeconds,
                              .metricsWebhookMaxAttempts, .metricsSnapshotIntervalSeconds])
        ]
        case .diagnostics: [
            .init("Protokollierung", [.logDetailMode, .logRetentionDays]),
            .init("Paketinventar", [.metricsPackageInventory, .metricsPackageInventoryMaxItems]),
            .init("Messwerte und Events", [.metricsRetentionDays, .metricsDebugMode])
        ]
        }
    }
}

struct PreferenceGroup: Identifiable {
    let title: String
    let keys: [CacheSetting]
    var id: String { title }

    init(_ title: String, _ keys: [CacheSetting]) { self.title = title; self.keys = keys }
}

struct PreferenceSpec {
    enum Control {
        case toggle, text, number(ClosedRange<Int64>), byteSize(bytesPerUnit: Int64), list, commaSeparatedList, multiline, choice([String])
    }

    let title: String
    let control: Control
    let optional: Bool
    let unit: String?
    let hint: String?

    init(_ title: String, _ control: Control, optional: Bool = false, unit: String? = nil, hint: String? = nil) {
        self.title = title
        self.control = control
        self.optional = optional
        self.unit = unit
        self.hint = hint
    }

    func parse(_ text: String) throws -> CacheSettingValue? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty && optional { return nil }
        switch control {
        case .toggle:
            if let boolean = Bool(value) { return .boolean(boolean) }
        case .number(let range):
            if let number = Int64(value), range.contains(number) { return .integer(number) }
        case .byteSize(let bytesPerUnit):
            let number = value.replacingOccurrences(of: ",", with: ".")
            let parts = number.split(separator: ".", omittingEmptySubsequences: false)
            let valid = parts.count <= 2 && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
            if valid, let parsed = Decimal(string: number, locale: Locale(identifier: "en_US_POSIX")) {
                var bytes = parsed * Decimal(bytesPerUnit)
                var rounded = Decimal()
                NSDecimalRound(&rounded, &bytes, 0, .plain)
                if rounded >= (optional ? 1 : 0), rounded <= Decimal(Int64.max) {
                    return .integer(NSDecimalNumber(decimal: rounded).int64Value)
                }
            }
        case .list, .commaSeparatedList:
            let acceptsCommas = if case .commaSeparatedList = control { true } else { false }
            let items = value.split { $0.isNewline || (acceptsCommas && $0 == ",") }
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !items.isEmpty { return .strings(items) }
        case .choice(let choices):
            if choices.contains(value) { return .string(value) }
        case .text, .multiline:
            if !value.isEmpty { return .string(value) }
        }
        throw CacheSettingsError.invalidValue
    }

    func display(_ value: CacheSettingValue?) -> String {
        switch value {
        case .boolean(let value): String(value)
        case .string(let string): string
        case .strings(let values):
            if case .commaSeparatedList = control {
                values.joined(separator: ", ")
            } else {
                values.joined(separator: "\n")
            }
        case .integer(let int):
            if case .byteSize(let bytesPerUnit) = control {
                NSDecimalNumber(decimal: Decimal(int) / Decimal(bytesPerUnit)).stringValue
            } else {
                String(int)
            }
        case nil: ""
        }
    }
}

extension CacheSetting {
    var spec: PreferenceSpec {
        switch self {
        case .listenAddress: .init("Listen-Adresse", .text, hint: ":: empfängt auf allen IPv4- und IPv6-Adressen. Eine einzelne IP beschränkt den Gateway auf diese Adresse.")
        case .listenPort: .init("HTTPS-Port", .number(1...65_535))
        case .tsoWorkaroundEnabled:
            .init("TSO-Fix aktivieren", .toggle,
                  hint: "Deaktiviert TCP Segmentation Offload systemweit auf diesem Mac. Bei langsamen Downloads über Ethernet aktivieren.")
        case .helperSocketPath: .init("Helper-Socket", .text, optional: true, hint: "Leer verwendet control.sock im Cache-Ordner.")
        case .cacheRoot: .init("Cache-Ordner", .text, hint: "Vorhandene Pakete werden beim Wechsel in den neuen Ordner übernommen.")
        case .minimumFreeBytes: .init("Freier Speicher mindestens", .byteSize(bytesPerUnit: 1_000_000_000), unit: "GB")
        case .maximumCacheBytes: .init("Cache-Quota", .byteSize(bytesPerUnit: 1_073_741_824), optional: true, unit: "GiB", hint: "Leer bedeutet ohne Quota.")
        case .maxConcurrentFills: .init("Maximale parallele Downloads", .number(1...256))
        case .fillQueueTimeoutSeconds: .init("Wartezeit pro Anfrage", .number(1...300), unit: "s")
        case .fillQueueMaxLength: .init("Maximale Warteschlangenlänge", .number(0...Int64.max), hint: "0 bedeutet ohne Längenlimit.")
        case .allowedPackageNames: .init("Erlaubte Paketnamen", .list, optional: true, hint: "Ein Paketname pro Zeile. Leer erlaubt alle Pakete.")
        case .jamfBaseURL: .init("Jamf-Pro-URL", .text, hint: "HTTPS-Basis-URL des Tenants.")
        case .jamfClientID: .init("Client-ID", .text)
        case .jamfTokenPath: .init("OAuth-Tokenpfad", .choice(["/api/v1/oauth/token", "/api/oauth/token"]))
        case .allowedDownloadHosts: .init("Erlaubte Download-Hosts", .commaSeparatedList, hint: "Hostnamen mit Kommas trennen. Nur Hostnamen ohne https:// oder Pfad eingeben.")
        case .upstreamRetryAttempts: .init("Wiederholungen bei Zeitüberschreitung", .number(0...12))
        case .gatewayHostname: .init("Hostname des Cachers", .text, optional: true,
                                     hint: "DNS-Name, über den Clients den Cache erreichen. Wird in den CSR übernommen.")
        case .tlsCertificateSHA256: .init("SHA-256-Fingerabdruck", .text, optional: true,
                                               hint: "Für eine vorhandene Identität im Systemschlüsselbund. Für den lokal erzeugten Schlüssel leer lassen.")
        case .tlsSANs: .init("Erforderliche Zertifikatsnamen (SAN)", .list, optional: true, hint: "Ein DNS-Name pro Zeile. Die ausgewählte Identität muss diese Namen enthalten.")
        case .tlsCertificateBundlePEMBase64: .init("Öffentliche Zertifikatskette", .multiline, optional: true, hint: "Signiertes Leaf und Zwischenzertifikate als Base64-PEM-Bundle. Leer verwendet das Startzertifikat oder die gewählte Identität.")
        case .logDetailMode: .init("Protokolldetails", .choice(["minimal", "detailed"]))
        case .logRetentionDays: .init("Aufbewahrung", .number(1...3650), unit: "Tage")
        case .healthPath: .init("Health-Pfad", .text)
        case .readyPath: .init("Readiness-Pfad", .text)
        case .metricsPath: .init("Metrikpfad", .text)
        case .metricsFormat: .init("Metrikformat", .choice(["json"]), hint: "Antwortformat des Monitoring-Endpunkts.")
        case .metricsRetentionDays:
            .init("Messwerte und Events behalten", .number(1...365), unit: "Tage",
                  hint: "Bestimmt, wie lange Messwerte und Eventdetails gespeichert werden.")
        case .metricsDebugMode:
            .init("Debug-Modus für Client-IPs", .toggle,
                  hint: "Erfasst vollständige Client-IPs für neue Events. Sie erscheinen bei aktivem Debug in den Eventdetails und im macOS Unified Log.")
        case .metricsSnapshotIntervalSeconds:
            .init("Intervall für Metrikberichte", .number(10...86_400), unit: "s",
                  hint: "Gilt für den Metrikendpunkt und den Webhook.")
        case .metricsWebhookEnabled:
            .init("Metriken per Webhook senden", .toggle,
                  hint: "Sendet denselben Bericht wie der Metrikendpunkt. Im vollständigen Inventarmodus enthält er auch Paketnamen.")
        case .metricsWebhookAllowedHosts:
            .init("Erlaubte Empfänger-Hosts", .commaSeparatedList, optional: true, hint: "Exakte Hostnamen mit Kommas trennen.")
        case .metricsWebhookAllowPrivateIPs:
            .init("Private Empfängeradressen erlauben", .toggle)
        case .metricsWebhookAuthMode:
            .init("Webhook-Authentifizierung", .choice(["none", "hmac"]))
        case .metricsWebhookHMACSecretFile:
            .init("Pfad zur HMAC-Schlüsseldatei", .text, optional: true,
                  hint: "Für HMAC-SHA256. Absoluter Pfad zu einer geschützten, root-eigenen Datei mit mindestens 32 Byte.")
        case .metricsWebhookTimeoutSeconds:
            .init("Zeitlimit je Versuch", .number(1...300), unit: "s")
        case .metricsWebhookMaxAttempts:
            .init("Versuche pro Bericht", .number(1...5))
        case .metricsPackageInventory:
            .init("Inventarmodus", .choice(MetricsInventoryMode.allCases.map(\.rawValue)),
                  hint: "Vollständig zeigt Paketnamen, Grösse und letzten Zugriff für alle Clients mit Zugriff auf den Metrikendpunkt.")
        case .metricsPackageInventoryMaxItems:
            .init("Maximale Pakete pro Antwort", .number(1...MetricsInventoryMode.maximumItems),
                  hint: "Gilt für den vollständigen Inventarmodus.")
        }
    }
}

@MainActor
@Observable
final class AdminPreferences {
    private(set) var current: CacheSettingsSnapshot?
    private(set) var tlsIdentity: TLSIdentityStatus?
    private(set) var gatewayAvailability: GatewayAvailability?
    private(set) var downloadAuthentication: DownloadAuthenticationStatus?
    private(set) var draft: [CacheSetting: String] = [:]
    private(set) var reset: Set<CacheSetting> = []
    private(set) var message: String?
    private(set) var reachable = false
    private(set) var saving = false
    private(set) var testingJamf = false
    private var authentication: (context: [CacheSettingValue?], source: CacheSettingsSnapshot.CredentialSource,
                                 result: JamfAuthenticationResult)?
    var jamfTestResult: JamfAuthenticationResult? {
        guard let authentication, authentication.context == jamfConnectionContext,
              authentication.source == current?.credentialSource else { return nil }
        return authentication.result
    }
    private(set) var checkingDistributionPoints = false
    private(set) var distributionPointReport: JamfDistributionPointReport?
    private(set) var distributionPointProblem: JamfDistributionPointReport.Problem?
    private var baseline: [String: CacheSettingValue]?
    private var submitted: CacheSettingsChange?

    private var team: String { Bundle.main.object(forInfoDictionaryKey: "JCDSDeveloperTeam") as? String ?? "" }
    var hasChanges: Bool { !draft.isEmpty || !reset.isEmpty }
    var canSave: Bool {
        reachable && !saving && submitted == nil && current?.phase != .applying && hasChanges
            && edited.allSatisfy { key in !isForced(key) && !hasInvalidInput(key) }
    }

    private var edited: Set<CacheSetting> { Set(draft.keys).union(reset) }

    func isForced(_ key: CacheSetting) -> Bool { current?.forced.contains(key.rawValue) == true }
    func hasLocal(_ key: CacheSetting) -> Bool { current?.local[key.rawValue] != nil }
    func isEdited(_ key: CacheSetting) -> Bool { draft[key] != nil || reset.contains(key) }

    func displayed(_ key: CacheSetting) -> String {
        if isForced(key) {
            return key.spec.display(current?.managed[key.rawValue])
        }
        if reset.contains(key) { return key.spec.display(key.defaultValue) }
        return draft[key] ?? key.spec.display(current?.local[key.rawValue] ?? key.defaultValue)
    }

    func set(_ key: CacheSetting, to value: String) {
        if Self.jamfConnectionFields.contains(key) { authentication = nil }
        guard !isForced(key), let current else { return }
        if baseline == nil { baseline = current.local }
        reset.remove(key)
        draft[key] = value == key.spec.display(current.local[key.rawValue] ?? key.defaultValue) ? nil : value
        if !hasChanges { baseline = nil }
        message = nil
    }

    func useDefault(_ key: CacheSetting) {
        if Self.jamfConnectionFields.contains(key) { authentication = nil }
        guard !isForced(key), let current else { return }
        if baseline == nil { baseline = current.local }
        draft[key] = nil
        if hasLocal(key) { reset.insert(key) }
        if !hasChanges { baseline = nil }
        message = nil
    }

    func discard() {
        draft.removeAll()
        reset.removeAll()
        baseline = nil
        message = nil
    }

    func poll() async {
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    func save() async {
        guard canSave, let current, let baseline else { return }
        saving = true
        message = nil
        defer { saving = false }
        do {
            guard edited.allSatisfy({ current.local[$0.rawValue] == baseline[$0.rawValue] }) else {
                throw CacheSettingsError.conflict
            }
            var values: [String: CacheSettingValue] = [:]
            var removed = Set(reset.map(\.rawValue))
            for (key, text) in draft {
                if let value = try key.spec.parse(text) { values[key.rawValue] = value }
                else { removed.insert(key.rawValue) }
            }
            let change = CacheSettingsChange(expectedLocal: current.local, values: values, removed: removed)
            try await CacheSettingsClient.requestChange(change, team: team)
            submitted = change
            await refresh()
        } catch {
            message = error.localizedDescription
        }
    }

    func hasInvalidInput(_ key: CacheSetting) -> Bool {
        guard !reset.contains(key) else { return false }
        do {
            _ = try key.spec.parse(displayed(key))
            return false
        } catch {
            return true
        }
    }

    var credentialIsManaged: Bool {
        current?.credentialIsManaged == true || current?.credentialSource == .managed
    }

    private static let jamfConnectionFields: Set<CacheSetting> = [.jamfBaseURL, .jamfClientID, .jamfTokenPath]

    private var jamfConnectionContext: [CacheSettingValue?] {
        Self.jamfConnectionFields.sorted { $0.rawValue < $1.rawValue }.flatMap { key in
            [current?.active[key.rawValue], current?.local[key.rawValue], current?.managed[key.rawValue]]
        }
    }

    var hasUnsavedJamfConnectionSettings: Bool { !edited.isDisjoint(with: Self.jamfConnectionFields) }

    var canTestJamf: Bool {
        reachable && !saving && !testingJamf && current?.phase != .applying
            && !hasUnsavedJamfConnectionSettings
            && !displayed(.jamfBaseURL).isEmpty && !displayed(.jamfClientID).isEmpty
    }

    func testJamf() async {
        guard canTestJamf, let source = current?.credentialSource else { return }
        let context = jamfConnectionContext
        testingJamf = true
        authentication = nil
        defer { testingJamf = false }
        let result = (try? await StatusClient.testJamfAuthentication(team: team)) ?? .unavailable
        guard !Task.isCancelled, context == jamfConnectionContext, source == current?.credentialSource,
              !hasUnsavedJamfConnectionSettings else { return }
        authentication = (context, source, result)
    }

    private static let distributionPointFields: [CacheSetting] = [
        .jamfBaseURL, .jamfClientID, .jamfTokenPath, .gatewayHostname, .tlsSANs, .listenPort
    ]

    private var distributionPointContext: [CacheSettingValue?] {
        Self.distributionPointFields.flatMap { key in
            [current?.active[key.rawValue], current?.local[key.rawValue], current?.managed[key.rawValue]]
        }
    }

    var hasDistributionPointNames: Bool {
        !displayed(.gatewayHostname).isEmpty || !displayed(.tlsSANs).isEmpty ||
            current?.active[CacheSetting.gatewayHostname.rawValue]?.string?.isEmpty == false ||
            current?.active[CacheSetting.tlsSANs.rawValue]?.strings?.isEmpty == false
    }

    var hasUnsavedDistributionPointSettings: Bool {
        !edited.isDisjoint(with: Self.distributionPointFields)
    }

    var canCheckDistributionPoints: Bool {
        canTestJamf && hasDistributionPointNames && !hasUnsavedDistributionPointSettings && !checkingDistributionPoints
    }

    var distributionPointConsoleURL: URL? {
        guard let value = current?.active[CacheSetting.jamfBaseURL.rawValue]?.string,
              let url = URL(string: value), url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    func checkDistributionPoints() async {
        guard canCheckDistributionPoints else { return }
        let context = distributionPointContext
        checkingDistributionPoints = true
        distributionPointProblem = nil
        defer { checkingDistributionPoints = false }
        let report: JamfDistributionPointReport
        do {
            report = try await StatusClient.inspectJamfDistributionPoints(team: team)
        } catch PlatformError.timeout {
            report = JamfDistributionPointReport(problem: .timeout)
        } catch {
            report = JamfDistributionPointReport(problem: .unavailable)
        }
        guard !Task.isCancelled, context == distributionPointContext else { return }
        if let problem = report.problem {
            distributionPointProblem = problem
        } else {
            distributionPointReport = report
        }
    }

    func saveSecret(_ secret: Data, account: String) async {
        authentication = nil
        guard reachable, !saving, !credentialIsManaged else { return }
        saving = true
        message = nil
        defer { saving = false }
        do {
            try await CacheSettingsClient.requestJamfSecret(secret, account: account, team: team)
            distributionPointReport = nil
            distributionPointProblem = nil
            await refresh()
            message = "Client-Secret im Systemschlüsselbund gespeichert"
        } catch {
            message = error.localizedDescription
        }
    }

    var webhookURLIsManaged: Bool { current?.forced.contains(CacheSettingsChange.webhookURLKey) == true }
    var webhookURLIsInvalid: Bool { current?.invalidKeys.contains(CacheSettingsChange.webhookURLKey) == true }

    func saveWebhookURL(_ value: String) async {
        guard let current, reachable, !saving, !webhookURLIsManaged else { return }
        saving = true
        message = nil
        defer { saving = false }
        do {
            let change = CacheSettingsChange(expectedLocal: current.local, values: [:], removed: [],
                                             webhookURL: value.trimmingCharacters(in: .whitespacesAndNewlines))
            try await CacheSettingsClient.requestChange(change, team: team)
            await refresh()
            message = value.isEmpty ? "Webhook-URL entfernt" : "Webhook-URL gespeichert"
        } catch {
            message = error.localizedDescription
        }
    }

    func csr() async throws -> TLSIdentityStatus.Request {
        try await CSRClient.request(team: team)
    }

    func regenerateCSR() async throws {
        try await CSRClient.requestRegeneration(team: team)
        await refresh()
    }

    func changeDownloadAuthentication(_ action: DownloadAuthenticationAction) async throws -> DownloadCredential? {
        let reply = try await DownloadAuthenticationClient.perform(action, team: team)
        if let status = reply.status { downloadAuthentication = status }
        return reply.credential
    }

    private func refresh() async {
        async let helperRead = try? StatusClient.read(.helper, team: team)
        async let gatewayRead = try? StatusClient.read(.gateway, team: team)
        let (status, gateway) = await (helperRead, gatewayRead)
        guard !Task.isCancelled else { return }
        tlsIdentity = gateway?.tlsIdentity
        gatewayAvailability = gateway?.gatewayAvailability
        downloadAuthentication = gateway?.downloadAuthentication
        guard let snapshot = status?.settings else {
            reachable = false
            return
        }
        reachable = true
        let previousDistributionPointContext = distributionPointContext
        current = snapshot
        if distributionPointContext != previousDistributionPointContext {
            distributionPointReport = nil
            distributionPointProblem = nil
        }
        if let submitted, snapshot.phase != .applying {
            self.submitted = nil
            if submitted.values.allSatisfy({ snapshot.local[$0.key] == $0.value }),
               submitted.removed.allSatisfy({ snapshot.local[$0] == nil }) {
                discard()
                message = snapshot.phase == .unconfigured ? "Gespeichert · Cache noch nicht konfiguriert" : "Einstellungen gespeichert"
            } else {
                message = CacheSettingsError.activation.localizedDescription
            }
        }
    }
}
