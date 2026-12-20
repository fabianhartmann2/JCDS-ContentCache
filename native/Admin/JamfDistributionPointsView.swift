import PlatformIPC
import SwiftUI

struct JamfDistributionPointsSection: View {
    let model: AdminPreferences
    @State private var expanded: Set<String> = []

    private var report: JamfDistributionPointReport? { model.distributionPointReport }

    var body: some View {
        Section {
            HStack(alignment: .center) {
                status
                Spacer(minLength: 16)
                Button("Einträge prüfen") { Task { await model.checkDistributionPoints() } }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!model.canCheckDistributionPoints)
            }
            if let help {
                Text(help)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.distributionPointProblem == .distributionPointPrivilege {
                    DistributionPointGuideLink("API-Rolle und Leserechte", destination: .permissions)
                }
            }
            if let report, let cachePort = report.cachePort {
                let sharedHosts = Dictionary(grouping: report.points, by: \.host)
                ForEach(report.points) { point in
                    DistributionPointRow(point: point, cachePort: cachePort, segmentProblem: report.segmentProblem,
                                         showRecordID: sharedHosts[point.host, default: []].count > 1,
                                         cacheAuthentication: model.downloadAuthentication,
                                         expanded: expansion(for: point.id))
                }
            }
        } header: {
            HStack {
                Text("File Share Distribution Points")
                Spacer()
                DistributionPointGuideLink("Einrichtung", destination: .distributionPoint,
                                           accessibilityTitle: "File Share Distribution Point einrichten")
            }
        }
        .onChange(of: report?.points.map(\.id), initial: true) { previous, next in
            expanded.formIntersection(next ?? [])
            if previous?.isEmpty != false, let first = next?.first { expanded.insert(first) }
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.checkingDistributionPoints {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Jamf Pro wird abgefragt").fontWeight(.medium)
                }
            } else if let problem = model.distributionPointProblem {
                Label(problem.title, systemImage: "exclamationmark.circle").fontWeight(.medium)
            } else if !model.reachable {
                Label("Helper nicht erreichbar", systemImage: "exclamationmark.circle").fontWeight(.medium)
            } else if let report {
                let title = switch report.points.count {
                case 0: "Kein passender Eintrag"
                case 1: "1 passender Eintrag"
                default: "\(report.points.count) passende Einträge"
                }
                Label(title, systemImage: report.points.isEmpty ? "exclamationmark.circle" : "list.bullet")
                    .fontWeight(.medium)
            } else {
                Label("Noch nicht geprüft", systemImage: "questionmark.circle").fontWeight(.medium)
            }
            if let checkedAt = report?.checkedAt {
                Text(model.distributionPointProblem == nil && model.reachable
                     ? "Geprüft \(checkedAt.formatted(.dateTime.day().month().hour().minute().second()))"
                     : "Letzte erfolgreiche Prüfung \(checkedAt.formatted(.dateTime.day().month().hour().minute().second()))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var help: String? {
        if model.hasUnsavedDistributionPointSettings { return "Übernimm die Änderungen vor der Prüfung." }
        if model.checkingDistributionPoints { return nil }
        if let problem = model.distributionPointProblem {
            return report != nil && problem != .distributionPointPrivilege
                ? "Die folgenden Ergebnisse stammen aus der letzten erfolgreichen Prüfung."
                : problem.guidance
        }
        if !model.reachable { return "Prüfe unter «Dienste», ob der Helper erreichbar ist." }
        if !model.hasDistributionPointNames { return "Lege unter «TLS» einen Hostnamen oder einen DNS-SAN fest." }
        if report == nil { return "Prüfe, welche Jamf-Einträge zu den DNS-Namen dieses Caches passen." }
        if report?.points.isEmpty == true { return "In Jamf Pro wurde kein File Share Distribution Point für die DNS-Namen dieses Caches gefunden." }
        return nil
    }

    private func expansion(for id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) }, set: { open in
            if open { expanded.insert(id) } else { expanded.remove(id) }
        })
    }
}

private struct DistributionPointRow: View {
    let point: JamfDistributionPoint
    let cachePort: Int
    let segmentProblem: JamfDistributionPointReport.Problem?
    let showRecordID: Bool
    let cacheAuthentication: DownloadAuthenticationStatus?
    @Binding var expanded: Bool

    private var portDiffers: Bool { point.hasPortMismatch(cachePort: cachePort) }
    private var authenticationDiffers: Bool {
        guard point.httpsEnabled, let cacheAuthentication, !cacheAuthentication.policy.invalidProfile else { return false }
        let expected = cacheAuthentication.policy.required ? "USERNAME_PASSWORD" : "NONE"
        return point.httpsAuthentication.map { $0 != expected } == true
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                if !point.httpsEnabled {
                    Label("HTTPS-Downloads sind für diesen Eintrag deaktiviert.", systemImage: "exclamationmark.triangle")
                }
                if point.match == .pendingName {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Dieser DNS-Name ist für den Cache noch nicht aktiv.", systemImage: "clock")
                        DistributionPointGuideLink("Aktives Zertifikat prüfen", destination: .tls)
                    }
                }
                if portDiffers, let port = point.httpsPort { portWarning(port) }
                if authenticationDiffers {
                    Label("Die Anmeldung in Jamf Pro weicht von der Einstellung dieses Caches ab.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    DistributionPointGuideLink("Download-Anmeldung einrichten", destination: .downloadAuthentication)
                }
                segmentRows
                Divider()
                LabeledContent {
                    Text(failover).foregroundStyle(.secondary)
                } label: {
                    Label("Ausweichziel", systemImage: "cloud")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Ausweichziel")
                .accessibilityValue(failover)
                DisclosureGroup("Technische Details") {
                    detail("Jamf-Datensatz-ID", point.id)
                    detail("HTTPS-Kontext", point.httpsContext.flatMap { $0.isEmpty ? "/" : $0 } ?? "–")
                    detail("Download-Authentifizierung", authentication)
                }
            }
            .padding(.leading, 20)
            .padding(.vertical, 6)
        } label: {
            header
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(point.name).fontWeight(.semibold)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                if let warning {
                    HStack(spacing: 6) {
                        Image(systemName: warning.icon).foregroundStyle(.orange).accessibilityHidden(true)
                        Text(warning.title)
                    }
                }
                Text(segmentSummary).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel([point.name, subtitle, warning?.title, segmentSummary].compactMap { $0 }.joined(separator: ", "))
    }

    private var subtitle: String {
        let endpoint: String
        if point.httpsEnabled, let port = point.httpsPort {
            endpoint = "https://\(point.host):\(port)"
        } else {
            endpoint = point.host
        }
        let match = switch point.match {
        case .hostname: "Aktiver Hostname"
        case .dnsSAN: "DNS-SAN"
        case .pendingName: "Gewünschter DNS-Name"
        }
        return [endpoint, match, showRecordID ? "ID \(point.id)" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private var warning: (title: String, icon: String)? {
        if !point.httpsEnabled { return ("HTTPS deaktiviert", "exclamationmark.triangle") }
        if portDiffers { return ("HTTPS-Port weicht ab", "exclamationmark.triangle") }
        if authenticationDiffers { return ("Download-Anmeldung weicht ab", "exclamationmark.triangle") }
        if point.httpsPort == nil { return ("HTTPS-Port nicht verfügbar", "exclamationmark.circle") }
        if point.match == .pendingName { return ("DNS-Name noch nicht aktiv", "clock") }
        if segmentProblem == .networkSegmentPrivilege { return ("Leserecht fehlt", "lock") }
        return nil
    }

    private var segmentSummary: String {
        switch point.segments?.count {
        case 0: "Keine Segmente"
        case 1: "1 Netzwerksegment"
        case let count?: "\(count) Netzwerksegmente"
        case nil: "Segmente nicht verifiziert"
        }
    }

    private var segmentRows: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("Zugewiesene Netzwerksegmente", systemImage: "network")
                    .fontWeight(.medium)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if point.segments != nil {
                    DistributionPointGuideLink("Zuweisung einrichten", destination: .networkSegments,
                                               accessibilityTitle: "Netzwerksegmente zuweisen")
                }
            }
            if let segments = point.segments {
                if segments.isEmpty {
                    Text("Diesem Eintrag sind keine Netzwerksegmente zugewiesen.").foregroundStyle(.secondary)
                }
                ForEach(segments) { segment in
                    detail(segment.name, segment.firstAddress + " – " + segment.lastAddress)
                        .monospacedDigit()
                }
            } else {
                Text(segmentProblem?.guidance ?? "Der Datensatzname ist in Jamf Pro mehrdeutig. Prüfe die Zuweisung dort.")
                    .foregroundStyle(.secondary)
                if segmentProblem == .networkSegmentPrivilege {
                    DistributionPointGuideLink("API-Rolle und Leserechte", destination: .permissions)
                }
            }
        }
    }

    private func portWarning(_ port: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("HTTPS-Port prüfen").fontWeight(.medium)
                Spacer(minLength: 12)
                DistributionPointGuideLink("HTTPS einrichten", destination: .distributionPoint)
            }
            detail("HTTPS-Port in Jamf Pro", port.formatted(.number.grouping(.never)))
            detail("HTTPS-Port des Caches", cachePort.formatted(.number.grouping(.never)))
            Text("Bei direktem Zugriff müssen die Ports übereinstimmen.").foregroundStyle(.secondary)
            Divider()
        }
    }

    private var failover: String {
        switch point.failover {
        case .cloud: "Cloud Distribution Point"
        case .distributionPoint(let name): name
        case .none: "Keines"
        case .unknown: "Nicht verifiziert"
        }
    }

    private var authentication: String {
        switch point.httpsAuthentication {
        case "NONE": "Keine"
        case "USERNAME_PASSWORD": "Benutzername und Passwort"
        default: "Nicht verifiziert"
        }
    }

    private func detail(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

struct DistributionPointGuideLink: View {
    enum Destination: String {
        case apiClient = "start/getting-started/#1-create-the-jamf-pro-api-client"
        case downloadAuthentication = "deploy/jamf/#require-download-authentication"
        case distributionPoint = "deploy/jamf/#create-a-local-distribution-point"
        case networkSegments = "deploy/jamf/#assign-the-cache-to-a-network-segment"
        case permissions = "deploy/jamf/#route-client-package-requests"
        case tls = "deploy/tls/#verify-the-active-certificate"
        case backgroundServices = "operate/cache/#check-background-services"
        case managedPause = "operate/cache/#pause-or-resume-the-gateway"
        case managedDeployment = "deploy/jamf/#deploy-the-cache-server"
        case issueCertificate = "deploy/tls/#create-a-request-and-get-it-signed"
        case clientTest = "start/getting-started/#3-verify-a-cold-request-and-a-local-hit"
    }

    private let title: String
    private let destination: Destination
    private let accessibilityTitle: String

    init(_ title: String, destination: Destination, accessibilityTitle: String? = nil) {
        self.title = title
        self.destination = destination
        self.accessibilityTitle = accessibilityTitle ?? title
    }

    var body: some View {
        if let url = URL(string: "https://fabianhartmann2.github.io/JCDS-ContentCache/" + destination.rawValue) {
            Link(destination: url) {
                HStack(spacing: 5) {
                    Text(title)
                    Image(systemName: "arrow.up.right").font(.caption2.weight(.medium)).accessibilityHidden(true)
                }
            }
            .font(.callout)
            .accessibilityLabel(accessibilityTitle)
            .help("Öffnet die Anleitung im Browser")
        }
    }
}

extension JamfDistributionPointReport.Problem {
    var title: String {
        switch self {
        case .configuration: "Prüfe die gespeicherten Einstellungen"
        case .credentials: "Zugangsdaten fehlen oder wurden abgelehnt"
        case .distributionPointPrivilege: "Leserecht für Verteilungspunkte fehlt"
        case .networkSegmentPrivilege: "Leserecht für Netzwerksegmente fehlt"
        case .unsupported: "Jamf-API-Endpunkt nicht verfügbar"
        case .timeout: "Zeitüberschreitung beim Prüfen"
        case .unavailable: "Jamf-Daten derzeit nicht verfügbar"
        case .invalidResponse: "Unerwartete Antwort von Jamf Pro"
        }
    }

    var guidance: String {
        switch self {
        case .distributionPointPrivilege: "Ergänze in der Jamf-API-Rolle das Leserecht «Read Distribution Points»."
        case .networkSegmentPrivilege: "Ergänze in der Jamf-API-Rolle das Leserecht «Read Network Segments»."
        case .configuration: "Prüfe die Jamf-Verbindung und den Hostnamen unter «TLS»."
        case .credentials: "Prüfe die Angaben mit «Authentifizierung testen»."
        default: title
        }
    }
}
