import AppKit
import CryptoKit
import PlatformIPC
import ServiceManagement
import SwiftUI

@Observable @MainActor
final class AdminNavigation {
    var settingsPane = PreferencePane.network
    var showsSetup = false
    var requestedStep: SetupStep?
    var setupReturnStep: SetupStep?

    func openSetup(at step: SetupStep? = nil) {
        requestedStep = step
        setupReturnStep = nil
        showsSetup = true
    }
}

struct OpenSetupAssistantCommand: View {
    let navigation: AdminNavigation
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Einrichtungsassistent öffnen") {
            openWindow(id: "monitor")
            navigation.openSetup()
        }
    }
}

enum SetupStep: Int, CaseIterable, Identifiable {
    case services, jamf, tls, routing, client

    var id: Self { self }

    var label: String {
        switch self {
        case .services: "Hintergrunddienste"
        case .jamf: "Jamf Pro"
        case .tls: "DNS und TLS"
        case .routing: "Paketverteilung"
        case .client: "Client-Test"
        }
    }

    var symbol: String {
        switch self {
        case .services: "server.rack"
        case .jamf: "link"
        case .tls: "lock.shield"
        case .routing: "point.3.connected.trianglepath.dotted"
        case .client: "laptopcomputer.and.arrow.down"
        }
    }

    var title: String {
        switch self {
        case .services: "Hintergrunddienste prüfen"
        case .jamf: "Jamf Pro verbinden"
        case .tls: "HTTPS vorbereiten"
        case .routing: "Paketverteilung einrichten"
        case .client: "Von einem Client-Mac testen"
        }
    }

    var introduction: String {
        switch self {
        case .services: "Prüfe, ob Gateway und Helper auf diesem Mac erreichbar sind."
        case .jamf: "Mit einem API-Client kann der Cache Pakete von Jamf Cloud Distribution Service abrufen."
        case .tls: "Verwende den DNS-Namen, über den Clients den Cache erreichen, und aktiviere das dazu passende Serverzertifikat."
        case .routing: "Weise den File Share Distribution Point den vorgesehenen Netzwerksegmenten in Jamf Pro zu."
        case .client: "Prüfe die vertrauenswürdige Verbindung und den lokalen Treffer anhand eines Testpakets."
        }
    }

    var guide: (String, DistributionPointGuideLink.Destination) {
        switch self {
        case .services: ("Hintergrunddienste prüfen", .backgroundServices)
        case .jamf: ("Jamf-API-Client einrichten", .apiClient)
        case .tls: ("Zertifikat ausstellen und aktivieren", .issueCertificate)
        case .routing: ("Distribution Point und Netzwerksegmente", .permissions)
        case .client: ("Ersten Download und lokalen Treffer prüfen", .clientTest)
        }
    }
}

struct SetupEvidence {
    let gateway: Status?
    let helper: Status?

    var settings: CacheSettingsSnapshot? { helper?.settings }
    var tls: TLSIdentityStatus? { gateway?.tlsIdentity }
    var servicesReady: Bool { gateway != nil && helper != nil && gateway?.helperReachable != false }
    var isManaged: Bool { settings?.forced.isEmpty == false || settings?.credentialIsManaged == true
        || settings?.credentialSource == .managed || tls?.certificate?.source == .managed }
    var isPaused: Bool {
        settings?.gatewayPause?.isPaused == true
            || gateway?.gatewayAvailability == .paused || gateway?.gatewayAvailability == .draining
    }
    var pauseManaged: Bool? {
        settings.map { $0.gatewayPause?.isManaged ?? $0.forced.contains(CacheSettingsChange.gatewayPausedKey) }
    }
    var effectiveHost: String? { tls?.activeHostname ?? settings?.active[CacheSetting.gatewayHostname.rawValue]?.string }
    var configuredHost: String? { tls?.desiredHostname ?? desired(.gatewayHostname)?.string }
    var port: Int64? { (settings?.active[CacheSetting.listenPort.rawValue] ?? CacheSetting.listenPort.defaultValue)?.integer }
    var endpoint: String? { effectiveHost.flatMap { host in port.map { "\(host):\($0)" } } }
    var jamfConfigured: Bool {
        desired(.jamfBaseURL)?.string?.isEmpty == false && desired(.jamfClientID)?.string?.isEmpty == false
            && settings?.credentialSource != nil && settings?.credentialSource != .unavailable
    }
    var tlsReady: Bool {
        guard let tls, let certificate = tls.certificate, certificate.source != .bootstrap,
              certificate.validUntil > .now, tls.change == nil, tls.missingDNSNames?.isEmpty != false,
              let effectiveHost, (configuredHost ?? effectiveHost).caseInsensitiveCompare(effectiveHost) == .orderedSame
        else { return false }
        return tls.isServing || isPaused
    }

    var bootstrapAvailable: Bool {
        guard let tls, let certificate = tls.certificate, certificate.source == .bootstrap,
              certificate.validUntil > .now, tls.isServing, let effectiveHost,
              (configuredHost ?? effectiveHost).caseInsensitiveCompare(effectiveHost) == .orderedSame
        else { return false }
        return certificate.dnsNames.contains { $0.caseInsensitiveCompare(effectiveHost) == .orderedSame }
    }

    var serverConfigured: Bool {
        servicesReady && settings?.phase == .active && jamfConfigured && (tlsReady || bootstrapAvailable)
            && (gateway?.cache?.ready == true || isPaused)
    }

    /// A missing status or pending setup transaction leaves the startup decision open.
    var initialSetupNeeded: Bool? {
        if isPaused || gateway?.cache != nil || tls?.isServing == true { return false }
        guard let settings else { return nil }
        if settings.phase == .active || !settings.active.isEmpty { return false }
        let pauseKey = CacheSettingsChange.gatewayPausedKey
        if settings.forced.contains(pauseKey), settings.managed[pauseKey]?.boolean == true { return false }
        return settings.phase == .applying ? nil : true
    }

    func clientTestAvailable(allowBootstrap: Bool = false) -> Bool {
        serverConfigured && !isPaused && tls?.isServing == true && (tlsReady || allowBootstrap && bootstrapAvailable)
    }

    var configurationID: String? {
        guard settings?.phase == .active, let endpoint, let certificate = tls?.certificate,
              let tenant = settings?.active[CacheSetting.jamfBaseURL.rawValue]?.string,
              let clientID = settings?.active[CacheSetting.jamfClientID.rawValue]?.string else { return nil }
        let names = certificate.dnsNames.sorted().joined(separator: ",")
        return SHA256.hash(data: Data([tenant, clientID, endpoint, names, certificate.fingerprint]
            .joined(separator: "\n").utf8)).description
    }

    func desired(_ key: CacheSetting) -> CacheSettingValue? {
        guard let settings else { return nil }
        if settings.forced.contains(key.rawValue) { return settings.managed[key.rawValue] }
        return settings.local[key.rawValue] ?? settings.active[key.rawValue] ?? key.defaultValue
    }
}

struct SetupAssistant: View {
    let monitor: LiveMeasurements
    let preferences: AdminPreferences
    let requestedStep: SetupStep?
    let showServices: (SetupStep) -> Void
    let showSettings: (PreferencePane, SetupStep) -> Void
    let dismiss: () -> Void
    @AppStorage("setupAssistantDeferred") private var deferred = false
    @AppStorage("setupAssistantCompletedConfiguration") private var completedConfiguration = ""
    @AppStorage("setupAssistantVerifiedClient") private var verifiedClient = ""
    @AppStorage("setupAssistantAcceptedBootstrap") private var acceptedBootstrap = ""
    @State private var step: SetupStep?
    @State private var approvals: [Service: BackgroundServices.State]?
    @State private var checkingServices = false
    @State private var trustedHTTPS = false
    @State private var verifiedDelivery = false
    @AppStorage("setupAssistantVerifiedDistribution") private var verifiedDistribution = ""

    private var evidence: SetupEvidence { SetupEvidence(gateway: monitor.gateway, helper: monitor.helper) }
    private var bootstrapAllowed: Bool { evidence.bootstrapAvailable && evidence.configurationID == acceptedBootstrap }
    private var clientTestAvailable: Bool { evidence.clientTestAvailable(allowBootstrap: bootstrapAllowed) }
    private var tlsStepComplete: Bool { evidence.tlsReady || bootstrapAllowed }
    private var previouslyCompleted: Bool { evidence.configurationID == completedConfiguration }
    private var clientVerified: Bool { evidence.configurationID == verifiedClient || previouslyCompleted }
    private var manualRouting: Bool { evidence.configurationID == verifiedDistribution }
    private var routingReport: JamfDistributionPointReport? {
        preferences.distributionPointProblem == nil ? preferences.distributionPointReport : nil
    }

    private var verifiedPoints: [JamfDistributionPoint] {
        guard let report = routingReport, report.segmentProblem == nil, let port = report.cachePort else { return [] }
        return report.points.filter { point in
            let rootContext = [nil, "", "/"].contains(point.httpsContext)
            let unauthenticated = point.httpsAuthentication?.uppercased() == "NONE"
            return point.match != .pendingName && point.httpsEnabled && point.httpsPort == port
                && rootContext && unauthenticated && point.failover == .cloud && point.segments?.isEmpty == false
        }
    }

    private var completed: Set<SetupStep> {
        var result: Set<SetupStep> = []
        if evidence.servicesReady { result.insert(.services) }
        if evidence.jamfConfigured && (preferences.jamfTestResult == .authenticated || evidence.serverConfigured || previouslyCompleted) {
            result.insert(.jamf)
        }
        if tlsStepComplete { result.insert(.tls) }
        if !verifiedPoints.isEmpty || manualRouting || previouslyCompleted { result.insert(.routing) }
        if clientVerified { result.insert(.client) }
        return result
    }

    private var nextStep: SetupStep? { SetupStep.allCases.first { !completed.contains($0) } }
    private var selected: SetupStep { step ?? requestedStep ?? nextStep ?? .client }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                navigation
                    .frame(width: 218)
                    .background(.quaternary.opacity(0.34))
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        details
                        guideLink
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 25)
                }
                .frame(maxWidth: .infinity)
            }
            .frame(height: 386)
            Divider()
            footer
        }
        .frame(width: 760)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { step = selected }
        .onChange(of: evidence.configurationID) {
            trustedHTTPS = false
            verifiedDelivery = false
        }
        .task { await preferences.poll() }
        .task(id: selected) {
            if selected == .services { await refreshApprovals() }
        }
        .environment(\.locale, Locale(identifier: "de_CH"))
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().interpolation(.high)
                .frame(width: 51, height: 51)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("JCDS Asset Cache einrichten")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Verbinde den Cache mit Jamf Pro und prüfe die Paketverteilung.")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 23)
        .padding(.vertical, 17)
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                Text("\(completed.count) von \(SetupStep.allCases.count) abgeschlossen")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                ProgressView(value: Double(completed.count), total: Double(SetupStep.allCases.count))
                    .progressViewStyle(.linear)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)

            VStack(spacing: 2) {
                ForEach(SetupStep.allCases) { step in
                    stepRow(step)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 20)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func stepRow(_ step: SetupStep) -> some View {
        let checked = completed.contains(step)
        let selected = selected == step
        let status: String = if checked {
            "Abgeschlossen"
        } else if step == nextStep {
            "Als Nächstes"
        } else {
            "Offen"
        }
        return Button { self.step = step } label: {
            HStack(spacing: 9) {
                Image(systemName: step.symbol)
                    .frame(width: 19)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(step.label).font(.callout.weight(selected ? .semibold : .medium))
                    Text(status).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if checked {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.green)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
            .contentShape(.rect)
            .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(step.label)
        .accessibilityValue(status)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(selected.title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(selected.introduction)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch selected {
            case .services: serviceContent
            case .jamf: jamfContent
            case .tls: tlsContent
            case .routing: routingContent
            case .client: clientContent
            }
        }
    }

    private var serviceContent: some View {
        VStack(alignment: .leading, spacing: 13) {
            statusGroup {
                serviceRow(.gateway, status: monitor.gateway)
                serviceRow(.helper, status: monitor.helper)
            }
            if approvals?.values.contains(.requiresApproval) == true {
                Text(evidence.isManaged
                     ? "Prüfe das MDM-Profil für Hintergrundobjekte. Die Freigabe wird benötigt, bevor die Dienste starten können."
                     : "Erlaube die Hintergrundobjekte in den Systemeinstellungen oder verteile das Freigabeprofil via MDM.")
                    .font(.callout).foregroundStyle(.secondary)
                if !evidence.isManaged {
                    Button("Anmeldeobjekte öffnen", action: SMAppService.openSystemSettingsLoginItems)
                }
            }
            if !evidence.servicesReady {
                HStack {
                    Button("Status erneut prüfen") {
                        Task {
                            checkingServices = true
                            defer { checkingServices = false }
                            await monitor.refreshStatus()
                            await refreshApprovals()
                        }
                    }
                    .disabled(checkingServices)
                    if checkingServices {
                        ProgressView().controlSize(.small).accessibilityLabel("Dienststatus wird geprüft")
                    }
                    Button("Dienste öffnen") { showServices(selected) }
                }
            }
            if evidence.isManaged || !evidence.servicesReady {
                DistributionPointGuideLink("Profile für die MDM-Bereitstellung", destination: .managedDeployment)
            }
        }
    }

    private func refreshApprovals() async {
        guard BackgroundServices.isBundled else { return }
        let status = try? await Task.detached(priority: .utility) { try BackgroundServices.status() }.value
        guard !Task.isCancelled else { return }
        approvals = status
    }

    private func serviceRow(_ service: Service, status: Status?) -> some View {
        let value: (String, String) = if status != nil {
            ("Erreichbar", "checkmark.circle.fill")
        } else {
            switch approvals?[service] {
            case .requiresApproval: ("Freigabe erforderlich", "clock")
            case .notFound, .notRegistered: ("Registrierung fehlt", "exclamationmark.triangle")
            default: ("Nicht erreichbar", "exclamationmark.triangle")
            }
        }
        return statusRow(service == .gateway ? "Gateway" : "Helper", value.0, icon: value.1)
    }

    private var jamfContent: some View {
        VStack(alignment: .leading, spacing: 13) {
            statusGroup {
                statusRow("Jamf-Pro-URL", evidence.desired(.jamfBaseURL)?.string.flatMap { URL(string: $0)?.host() } ?? "Fehlt",
                          icon: evidence.settings?.forced.contains(CacheSetting.jamfBaseURL.rawValue) == true ? "lock" : nil)
                statusRow("Client-Secret", credentialStatus, icon: preferences.credentialIsManaged ? "lock" : nil)
                statusRow("Authentifizierung", preferences.jamfTestResult == .authenticated ? "Bestätigt" : "Noch nicht bestätigt",
                          icon: preferences.jamfTestResult == .authenticated ? "checkmark.circle.fill" : nil)
            }
            if evidence.settings?.phase == .invalidProfile {
                Text("Das Einstellungsprofil enthält ungültige Werte. Prüfe die verwalteten Felder und korrigiere das Profil in Jamf Pro.")
                    .font(.callout).foregroundStyle(.secondary)
                DistributionPointGuideLink("Einstellungsprofil prüfen", destination: .managedDeployment)
            }
            if evidence.jamfConfigured && preferences.current != nil {
                JamfConnectionTestRow(model: preferences)
            }
            if !completed.contains(.jamf) || preferences.jamfTestResult == .credentials {
                Button("Jamf-Einstellungen öffnen") { showSettings(.jamf, selected) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var credentialStatus: String {
        switch evidence.settings?.credentialSource {
        case .systemKeychain: "Im Systemschlüsselbund"
        case .managed: "Durch MDM verwaltet"
        default: evidence.settings?.credentialIsManaged == true ? "Verwalteter Wert fehlt" : "Fehlt"
        }
    }

    private var tlsContent: some View {
        VStack(alignment: .leading, spacing: 13) {
            statusGroup {
                statusRow("Hostname", evidence.configuredHost ?? evidence.effectiveHost ?? "Fehlt",
                          icon: evidence.settings?.forced.contains(CacheSetting.gatewayHostname.rawValue) == true ? "lock" : nil)
                let names = evidence.desired(.tlsSANs)?.strings ?? []
                statusRow("DNS-Namen (SAN)", names.isEmpty ? (evidence.configuredHost ?? "—") : names.joined(separator: ", "),
                          icon: evidence.settings?.forced.contains(CacheSetting.tlsSANs.rawValue) == true ? "lock" : nil)
                statusRow("Aktive Identität", tlsStatus, icon: evidence.tlsReady ? "checkmark.circle.fill" : "exclamationmark.triangle")
            }
            if let active = evidence.effectiveHost, let configured = evidence.configuredHost,
               active.caseInsensitiveCompare(configured) != .orderedSame, !evidence.tlsReady {
                Text("Weiterhin aktiv: \(active)").font(.callout).foregroundStyle(.secondary)
            }
            if evidence.bootstrapAvailable, let id = evidence.configurationID {
                Toggle("Selbstsigniertes Zertifikat für den Test verwenden",
                       isOn: Binding(get: { bootstrapAllowed }, set: { acceptedBootstrap = $0 ? id : "" }))
                Text("Der Testclient muss dem Zertifikat ausdrücklich vertrauen. Die HTTPS-Prüfung bleibt aktiv.")
                    .font(.caption).foregroundStyle(.secondary)
                revealBootstrapCertificate
            } else if evidence.tls?.certificate?.source == .bootstrap && evidence.effectiveHost == nil {
                Text("Lege einen DNS-Namen fest, über den der Testclient den Cache erreichen kann.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !evidence.tlsReady {
                Button("TLS-Einstellungen öffnen") { showSettings(.tls, selected) }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var tlsStatus: String {
        if evidence.tlsReady { return "Signiertes Serverzertifikat" }
        if monitor.state == .expired { return "Zertifikat abgelaufen" }
        if evidence.tls?.certificate?.source == .bootstrap { return "Selbstsigniertes Startzertifikat" }
        switch evidence.tls?.change {
        case .awaitingCertificate: return "Wartet auf signiertes Zertifikat"
        case .invalidCertificate: return "Zertifikat passt nicht zur Konfiguration"
        case .invalidNames: return "DNS-Namen im Zertifikat fehlen"
        case .requestUnavailable: return "CSR nicht verfügbar"
        case nil: break
        }
        return "Kein aktives Zertifikat"
    }

    private var routingContent: some View {
        VStack(alignment: .leading, spacing: 13) {
            statusGroup {
                statusRow("File Share Distribution Points", routingStatus)
                statusRow("HTTPS-Adresse", evidence.endpoint ?? "Wird nach der TLS-Einrichtung angezeigt")
                if verifiedPoints.isEmpty {
                    statusRow("Netzwerksegmente", manualRouting || previouslyCompleted ? "Bestätigt" : "In Jamf Pro zuweisen")
                } else {
                    ForEach(verifiedPoints) { point in
                        statusRow(point.name, (point.segments ?? []).map(\.name).joined(separator: ", "))
                    }
                }
                statusRow("Ausweichziel", !verifiedPoints.isEmpty || manualRouting || previouslyCompleted
                          ? "Cloud Distribution Point" : "In Jamf Pro festlegen")
            }
            if let problem = preferences.distributionPointProblem ?? routingReport?.segmentProblem {
                Text(problem.guidance).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(routingReport == nil ? "Jamf-Einträge prüfen" : "Einträge erneut prüfen") {
                    if manualRouting { verifiedDistribution = "" }
                    Task { await preferences.checkDistributionPoints() }
                }
                .disabled(!preferences.canCheckDistributionPoints)
                if preferences.checkingDistributionPoints {
                    ProgressView().controlSize(.small).accessibilityLabel("Jamf-Einträge werden geprüft")
                }
                Button("Jamf-Einstellungen öffnen") { showSettings(.jamf, selected) }
            }
            if verifiedPoints.isEmpty && !previouslyCompleted && tlsStepComplete, let id = evidence.configurationID {
                Toggle("Ich habe in Jamf Pro den HTTPS-Verteilungspunkt, die Netzwerksegment-Zuweisung und den Cloud-Fallback geprüft.",
                       isOn: Binding(get: { manualRouting }, set: { verifiedDistribution = $0 ? id : "" }))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var routingStatus: String {
        if verifiedPoints.count == 1 { return "1 passender Eintrag bestätigt" }
        if !verifiedPoints.isEmpty { return "\(verifiedPoints.count) passende Einträge bestätigt" }
        if previouslyCompleted || manualRouting { return "Bestätigt" }
        if let report = routingReport {
            return report.points.isEmpty ? "Kein passender Eintrag" : "Passende Einträge prüfen"
        }
        return "Noch nicht geprüft"
    }

    private var clientContent: some View {
        VStack(alignment: .leading, spacing: 13) {
            statusGroup {
                statusRow("HTTPS-Endpunkt", evidence.endpoint ?? "Noch nicht aktiv")
                statusRow("Paketquellen", "Erster Abruf JCDS · zweiter Abruf LOCAL")
            }
            if clientVerified {
                Label("Client-Test bestätigt", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if evidence.isPaused {
                Label(evidence.pauseManaged == true
                      ? "Der Cache ist durch MDM pausiert. Hebe die Pause im Profil vor dem Client-Test auf."
                      : "Der Cache ist pausiert. Prüfe den Status unter «Dienste».",
                      systemImage: "pause.circle")
                    .foregroundStyle(.secondary)
                if evidence.pauseManaged == true {
                    DistributionPointGuideLink("MDM-Pause verwalten", destination: .managedPause)
                } else {
                    Button("Dienste öffnen") { showServices(selected) }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Der Client vertraut dem HTTPS-Zertifikat.", isOn: $trustedHTTPS)
                    Toggle("Der erste Abruf kam von JCDS, der zweite aus dem lokalen Cache.", isOn: $verifiedDelivery)
                }
                .disabled(!clientTestAvailable)
                if !clientTestAvailable {
                    Text(clientTestBlocker).font(.caption).foregroundStyle(.secondary)
                    if !tlsStepComplete {
                        Button("Zu DNS und TLS") { step = .tls }.buttonStyle(.link)
                    }
                } else if bootstrapAllowed {
                    revealBootstrapCertificate
                }
                Button("Client-Test bestätigen") {
                    if let id = evidence.configurationID { verifiedClient = id }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!trustedHTTPS || !verifiedDelivery || !clientTestAvailable || evidence.configurationID == nil)
            }
        }
    }

    private var revealBootstrapCertificate: some View {
        Button("Öffentliches Zertifikat im Finder anzeigen") {
            let certificate = URL(fileURLWithPath: "/Library/Application Support/ch.appfruit.jcds-cache/tls/jcds-cache-bootstrap.pem")
            NSWorkspace.shared.activateFileViewerSelecting([certificate])
        }
        .buttonStyle(.link)
    }

    private var clientTestBlocker: String {
        if evidence.bootstrapAvailable && !bootstrapAllowed {
            return "Bestätige das selbstsignierte Zertifikat unter «DNS und TLS», um den Test zu starten."
        }
        if evidence.effectiveHost == nil {
            return "Lege unter «DNS und TLS» den DNS-Namen für den Testclient fest."
        }
        if !tlsStepComplete {
            return "Aktiviere unter «DNS und TLS» ein zum Hostnamen passendes Zertifikat."
        }
        if !evidence.jamfConfigured {
            return "Vervollständige die Jamf-Verbindung, bevor du einen Paketabruf testest."
        }
        return "Warte auf einen betriebsbereiten HTTPS-Endpunkt."
    }

    private func statusGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11, content: content)
            .padding(14)
            .background(.quaternary.opacity(0.31), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary, lineWidth: 1) }
    }

    private func statusRow(_ label: String, _ value: String, icon: String? = nil) -> some View {
        LabeledContent(label) {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .foregroundStyle(icon == "checkmark.circle.fill" ? Color.green : .secondary)
                        .accessibilityHidden(true)
                }
                Text(value).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.secondary)
        }
        .font(.callout)
    }

    private var guideLink: some View {
        let (title, target) = selected.guide
        return DistributionPointGuideLink(title, destination: target)
    }

    private var footer: some View {
        HStack {
            Button("Später") {
                deferred = true
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            Spacer()
            if let previous = SetupStep(rawValue: selected.rawValue - 1) {
                Button("Zurück") { step = previous }
            }
            Button(nextStep == nil ? "Einrichtung abschliessen" : "Weiter") {
                if nextStep == nil, let id = evidence.configurationID {
                    completedConfiguration = id
                    deferred = true
                    dismiss()
                } else {
                    step = SetupStep(rawValue: selected.rawValue + 1) ?? nextStep
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(nextStep == nil ? evidence.configurationID == nil : !completed.contains(selected))
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 13)
    }
}
