import Foundation
import Observation

enum PreferencePane: String, CaseIterable, Identifiable {
    case network = "Netzwerk"
    case cache = "Cache"
    case jamf = "Jamf"
    case tls = "TLS"
    case diagnostics = "Diagnose"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .network: "network"
        case .cache: "internaldrive"
        case .jamf: "shippingbox"
        case .tls: "lock.shield"
        case .diagnostics: "stethoscope"
        }
    }

    var groups: [PreferenceGroup] {
        switch self {
        case .network: [
            .init("Gateway", [.listenAddress, .listenPort]),
            .init("Lokale Kommunikation", [.helperSocketPath])
        ]
        case .cache: [
            .init("Speicher", [.cacheRoot, .minimumFreeBytes, .maximumCacheBytes]),
            .init("Fills und Warteschlange", [.maxConcurrentFills, .fillQueueTimeoutSeconds, .fillQueueMaxLength]),
            .init("Pakete", [.allowedPackageNames])
        ]
        case .jamf: [
            .init("Jamf Pro", [.jamfBaseURL, .jamfClientID, .jamfTokenPath]),
            .init("Downloads", [.allowedDownloadHosts, .upstreamRetryAttempts])
        ]
        case .tls: [
            .init("Zertifikatsidentität", [.tlsCertificateSHA256, .tlsSANs, .tlsCertificateBundlePEMBase64])
        ]
        case .diagnostics: [
            .init("Protokollierung", [.logDetailMode, .logRetentionDays]),
            .init("Messwerte und Events", [.metricsRetentionDays, .metricsDebugMode]),
            .init("Monitoring-Endpunkte", [.healthPath, .readyPath, .metricsPath, .metricsFormat])
        ]
        }
    }
}

struct PreferenceGroup: Identifiable {
    let title: String
    let keys: [PreferenceKey]
    var id: String { title }

    init(_ title: String, _ keys: [PreferenceKey]) {
        self.title = title
        self.keys = keys
    }
}

enum PreferenceKey: String, CaseIterable, Identifiable {
    case listenAddress, listenPort, helperSocketPath
    case cacheRoot, minimumFreeBytes, maximumCacheBytes
    case maxConcurrentFills, fillQueueTimeoutSeconds, fillQueueMaxLength, allowedPackageNames
    case jamfBaseURL, jamfClientID, jamfTokenPath, allowedDownloadHosts, upstreamRetryAttempts
    case tlsCertificateSHA256, tlsSANs, tlsCertificateBundlePEMBase64
    case logDetailMode, logRetentionDays, healthPath, readyPath, metricsPath, metricsFormat
    case metricsRetentionDays, metricsDebugMode

    var id: Self { self }

    var spec: PreferenceSpec {
        switch self {
        case .listenAddress: .init("Listen-Adresse", .text, "127.0.0.1")
        case .listenPort: .init("HTTPS-Port", .number(1...65_535), "8443")
        case .helperSocketPath:
            .init("Helper-Socket", .text, "/Library/Application Support/ch.appfruit.jcds-cache/run/helper.sock", planned: true)
        case .cacheRoot:
            .init("Cache-Ordner", .text, "/Library/Application Support/ch.appfruit.jcds-cache")
        case .minimumFreeBytes:
            .init("Freier Speicher mindestens", .gibibytes(optional: false), "1", unit: "GiB")
        case .maximumCacheBytes:
            .init("Cache-Quota", .gibibytes(optional: true), "", unit: "GiB", hint: "Leer bedeutet ohne Quota.")
        case .maxConcurrentFills:
            .init("Maximale parallele Fills", .number(1...256), "8")
        case .fillQueueTimeoutSeconds:
            .init("Wartezeit pro Anfrage", .number(1...300), "30", unit: "s")
        case .fillQueueMaxLength:
            .init("Maximale Warteschlangenlänge", .number(0...Int.max), "0", hint: "0 bedeutet ohne Längenlimit.")
        case .allowedPackageNames:
            .init("Erlaubte Paketnamen", .list, "", hint: "Ein Paketname pro Zeile. Leer erlaubt alle Pakete.")
        case .jamfBaseURL:
            .init("Jamf-Pro-URL", .text, "https://caching.example.invalid")
        case .jamfClientID:
            .init("Client-ID", .text, "jcds-cache-zrh-demo")
        case .jamfTokenPath:
            .init("OAuth-Tokenpfad", .choice(["/api/v1/oauth/token", "/api/oauth/token"]), "/api/v1/oauth/token")
        case .allowedDownloadHosts:
            .init("Erlaubte Download-Hosts", .list, "assets.example.invalid", hint: "Ein exakter HTTPS-Hostname pro Zeile.")
        case .upstreamRetryAttempts:
            .init("Wiederholungen bei Fehlern", .number(0...12), "3", planned: true)
        case .tlsCertificateSHA256:
            .init("SHA-256-Fingerabdruck", .text, String(repeating: "A314C0F2", count: 8), hint: "Die Identität liegt im Systemschlüsselbund.")
        case .tlsSANs:
            .init("Weitere Zertifikatsnamen (SAN)", .list, "cache-zrh.example.invalid", hint: "Ein DNS-Name pro Zeile.", planned: true)
        case .tlsCertificateBundlePEMBase64:
            .init("Öffentliche Zertifikatskette", .multiline, "", hint: "PEM-Bundle als Base64. Leer verwendet die Kette der Identität.")
        case .logDetailMode:
            .init("Protokolldetails", .choice(["Minimal", "Detailliert"]), "Minimal", planned: true)
        case .logRetentionDays:
            .init("Aufbewahrung", .number(1...3650), "14", unit: "Tage", planned: true)
        case .metricsRetentionDays:
            .init("Messwerte und Events behalten", .number(1...365), "30", unit: "Tage",
                  hint: "Bestimmt den verfügbaren Zeitraum für Auswertungen und Eventdetails.")
        case .metricsDebugMode:
            .init("Debug-Modus für Client-IPs", .toggle, "false",
                  hint: "Erfasst die vollständige Client-IP für neue Events. Sie ist im Debug-Modus in den Eventdetails sichtbar.")
        case .healthPath:
            .init("Health-Pfad", .text, "/health", planned: true)
        case .readyPath:
            .init("Readiness-Pfad", .text, "/ready", planned: true)
        case .metricsPath:
            .init("Metrikpfad", .text, "/metrics", planned: true)
        case .metricsFormat:
            .init("Metrikformat", .choice(["JSON"]), "JSON", hint: "Antwortformat des Monitoring-Endpunkts.", planned: true)
        }
    }
}

struct PreferenceSpec {
    enum Control {
        case text, number(ClosedRange<Int>), gibibytes(optional: Bool)
        case choice([String]), list, multiline, toggle
    }

    let title: String
    let control: Control
    let initial: String
    let unit: String?
    let hint: String?
    let planned: Bool

    init(_ title: String, _ control: Control, _ initial: String,
         unit: String? = nil, hint: String? = nil, planned: Bool = false) {
        self.title = title
        self.control = control
        self.initial = initial
        self.unit = unit
        self.hint = hint
        self.planned = planned
    }
}

enum DemoProfile: String {
    case valid = "Standort Zürich"
    case debug = "Debug-Modus"
    case invalid = "Ungültiges Standortprofil"

    var values: [PreferenceKey: String] {
        switch self {
        case .valid: [.maxConcurrentFills: "12", .fillQueueTimeoutSeconds: "45", .metricsRetentionDays: "30",
                      .allowedDownloadHosts: "assets.example.invalid\nbackup.example.invalid"]
        case .debug: [.metricsDebugMode: "true"]
        case .invalid: [.listenPort: "70000", .maxConcurrentFills: "12"]
        }
    }
}

@MainActor
@Observable
final class Preferences {
    private(set) var local: [PreferenceKey: String] = [.listenAddress: "0.0.0.0", .maxConcurrentFills: "6"]
    private(set) var draft: [PreferenceKey: String] = [:]
    private(set) var resetKeys: Set<PreferenceKey> = []
    private(set) var profile: DemoProfile?
    private(set) var active: [PreferenceKey: String] = [:]
    private(set) var notice: Notice?

    var metricsDebugEnabled: Bool { active[.metricsDebugMode] == "true" }

    enum Notice: Equatable {
        case applied
        case invalidProfile
    }

    init() { active = resolved(local: local) }

    var hasChanges: Bool {
        draft.keys.contains { profile?.values[$0] == nil }
            || resetKeys.contains { profile?.values[$0] == nil }
    }
    var canApply: Bool { hasChanges && problems.isEmpty }

    var problems: [PreferenceKey: String] {
        Self.validate(resolved(local: proposedLocal))
    }

    func displayed(_ key: PreferenceKey) -> String {
        if let forced = profile?.values[key] { return forced }
        if resetKeys.contains(key) { return key.spec.initial }
        return draft[key] ?? local[key] ?? key.spec.initial
    }

    func set(_ key: PreferenceKey, to value: String) {
        guard profile?.values[key] == nil else { return }
        resetKeys.remove(key)
        draft[key] = value == (local[key] ?? key.spec.initial) ? nil : value
        if notice == .applied { notice = nil }
    }

    func useDefault(_ key: PreferenceKey) {
        guard profile?.values[key] == nil else { return }
        draft[key] = nil
        if local[key] != nil { resetKeys.insert(key) }
        if notice == .applied { notice = nil }
    }

    func discard() {
        draft.removeAll()
        resetKeys.removeAll()
    }

    func apply() {
        guard canApply else { return }
        local = proposedLocal
        active = resolved(local: local)
        draft = draft.filter { profile?.values[$0.key] != nil }
        resetKeys = resetKeys.filter { profile?.values[$0] != nil }
        notice = .applied
    }

    func changeProfile(_ newProfile: DemoProfile?) {
        profile = newProfile
        let candidate = resolved(local: local)
        if Self.validate(candidate).isEmpty {
            active = candidate
            notice = nil
        } else {
            notice = .invalidProfile
        }
    }

    private var proposedLocal: [PreferenceKey: String] {
        let editableDraft = draft.filter { profile?.values[$0.key] == nil }
        var result = local.merging(editableDraft) { _, edit in edit }
        for key in resetKeys where profile?.values[key] == nil { result[key] = nil }
        return result
    }

    private func resolved(local: [PreferenceKey: String]) -> [PreferenceKey: String] {
        Dictionary(uniqueKeysWithValues: PreferenceKey.allCases.map { key in
            (key, profile?.values[key] ?? local[key] ?? key.spec.initial)
        })
    }

    private static func validate(_ values: [PreferenceKey: String]) -> [PreferenceKey: String] {
        var problems: [PreferenceKey: String] = [:]
        for (key, value) in values {
            switch key.spec.control {
            case .number(let interval):
                if Int(value).map(interval.contains) != true {
                    problems[key] = interval.upperBound == Int.max
                        ? "Gib eine ganze Zahl ab \(interval.lowerBound) ein."
                        : "Gib eine ganze Zahl von \(interval.lowerBound) bis \(interval.upperBound) ein."
                }
            case .gibibytes(let optional):
                if !value.isEmpty || !optional {
                    let number = value.replacingOccurrences(of: ",", with: ".")
                    let components = number.split(separator: ".", omittingEmptySubsequences: false)
                    let digits = components.count <= 2 && components.allSatisfy {
                        !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
                    }
                    let bytes = digits
                        ? Decimal(string: number, locale: Locale(identifier: "en_US_POSIX")).map { $0 * 1_073_741_824 }
                        : nil
                    if bytes.map({ $0 >= (optional ? 1 : 0) && $0 <= Decimal(Int64.max) }) != true {
                        problems[key] = optional
                            ? "Gib eine positive Speichermenge in GiB ein."
                            : "Gib eine Speichermenge von 0 GiB oder mehr ein."
                    }
                }
            case .toggle:
                if Bool(value) == nil { problems[key] = "Erwartet wird Ein oder Aus." }
            case .choice(let options):
                if !options.contains(value) { problems[key] = "Wähle einen Wert aus der Liste." }
            default:
                break
            }
            switch key {
            case .cacheRoot, .helperSocketPath, .healthPath, .readyPath, .metricsPath:
                if !value.hasPrefix("/") { problems[key] = "Der Pfad muss mit / beginnen." }
            case .jamfBaseURL:
                let url = URLComponents(string: value)
                if url?.scheme != "https" || url?.host?.contains(".") != true || url?.user != nil
                    || url?.password != nil || url?.query != nil || url?.fragment != nil
                    || (url?.path.isEmpty != true && url?.path != "/") || (url?.port != nil && url?.port != 443) {
                    problems[key] = "Gib die HTTPS-Basis-URL des Jamf-Tenants ein."
                }
            case .jamfClientID, .listenAddress:
                if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    problems[key] = "Dieses Feld ist erforderlich."
                }
            case .allowedDownloadHosts:
                let hosts = value.split(whereSeparator: \.isNewline)
                if hosts.isEmpty || hosts.contains(where: { !$0.contains(".") || $0.contains(where: \.isWhitespace) || $0.contains("/") || $0.contains("*") || $0.contains(":") }) {
                    problems[key] = "Gib mindestens einen exakten DNS-Hostnamen ein."
                }
            case .tlsCertificateSHA256:
                if value.utf8.count != 64 || !value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) {
                    problems[key] = "Gib einen SHA-256-Fingerabdruck mit 64 Hex-Zeichen ein."
                }
            case .tlsCertificateBundlePEMBase64:
                if !value.isEmpty && Data(base64Encoded: value, options: .ignoreUnknownCharacters)?.isEmpty != false {
                    problems[key] = "Gib die öffentliche Zertifikatskette als Base64 ein."
                }
            default:
                break
            }
        }
        return problems
    }
}
