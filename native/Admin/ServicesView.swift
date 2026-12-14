import PlatformIPC
import SwiftUI

struct ServicesView: View {
    let model: LiveMeasurements
    @Binding var selection: ServiceNode
    let inventory: ObservationSnapshot?
    let showTLS: () -> Void
    let showJamf: () -> Void
    let showPackages: () -> Void
    @State private var confirmPause = false

    private var endpoint: String? { SetupEvidence(gateway: model.gateway, helper: model.helper).endpoint }
    private var fill: FillMetrics? { model.gateway?.cache?.helper }
    private var activeClients: Int? { model.gateway?.cache?.traffic?.activeDownloads }
    private var jamfActivity: JamfPackageActivity? { model.helper?.jamfPackageActivity }
    private var acceptsClients: Bool {
        model.gateway?.cache?.tls == true && model.gateway?.gatewayAvailability == nil
            && model.tlsWarning?.blocksHTTPS != true
    }

    var body: some View {
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                header {
                    selection = .gateway
                    scroll.scrollTo("service-details", anchor: .bottom)
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let issue = model.cacheFolderIssue {
                            GroupBox("Cache-Ordner blockiert den Start") {
                                VStack(alignment: .leading, spacing: 8) {
                                    Label(issue.explanation, systemImage: "folder.badge.gearshape")
                                    CacheFolderRepairControls(model: model, issue: issue)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        Text("Paketverteilung").font(.headline).accessibilityAddTraits(.isHeader)
                        ServiceFlowView(selection: $selection, reading: reading, acceptsClients: acceptsClients,
                                        helperAvailable: model.gateway?.helperReachable == true,
                                        hasActiveFill: (fill?.active ?? 0) > 0, jamfObserved: jamfActivity != nil)
                        details.id("service-details")
                        if BackgroundServices.isBundled { BackgroundServicesSection() }
                    }
                    .frame(maxWidth: 1040)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .alert("Cache pausieren?", isPresented: $confirmPause) {
            Button("Abbrechen", role: .cancel) {}
            Button("Cache pausieren") { Task { await model.setGatewayPaused(true) } }
                .disabled(!model.canChangeGatewayPause)
        } message: {
            Text("Der Cache nimmt keine neuen HTTPS-Anfragen mehr an. Laufende Anfragen erhalten bis zu 30 Sekunden zum Abschliessen. Die Pause bleibt bis zum Fortsetzen aktiv.")
        }
    }

    private func header(showGateway: @escaping () -> Void) -> some View {
        HStack(spacing: 16) {
            Text("Dienste").font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Button(action: showGateway) {
                HStack(spacing: 8) {
                    VStack(alignment: .trailing, spacing: 3) {
                        ServiceStateLabel(LocalizedStringKey(https.text), https.state ?? .unknown)
                            .font(.callout.weight(.semibold))
                        if let endpoint {
                            Text(endpoint).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 4)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .help("Gateway-Details anzeigen")
        }
        .frame(maxWidth: 1040)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
    }

    private var https: ServiceReading {
        switch model.state {
        case .live where model.tlsWarning != nil:
            return .init(text: "HTTPS aktiv · Zertifikat prüfen", state: .warning)
        case .live where acceptsClients:
            return .init(text: "HTTPS bereit", state: .available)
        case .live:
            return .init(text: "HTTPS nicht bereit", state: .warning)
        case .loading:
            return .init(text: "HTTPS wird geprüft …", state: .waiting)
        case .offline:
            return .init(text: "Gateway nicht erreichbar", state: .blocked)
        default:
            return .init(text: model.state.title, state: model.state.statusStyle)
        }
    }

    private func reading(_ node: ServiceNode) -> ServiceReading {
        switch node {
        case .clients:
            if let activeClients {
                return .init(text: activeClients == 1 ? "1 laufender Abruf" : "\(activeClients.formatted()) laufende Abrufe")
            }
            return .init(text: "Paketabrufe über HTTPS")
        case .gateway:
            return https
        case .cache:
            if let inventory { return .init(text: "\(inventory.cachedPackages.formatted()) Pakete") }
            return .init(text: "Bestand nicht verfügbar")
        case .helper:
            if model.helper?.cacheFolderIssue != nil { return .init(text: "Start blockiert", state: .blocked) }
            if model.state == .loading { return .init(text: "Wird geprüft …", state: .waiting) }
            guard model.helper != nil, model.gateway?.helperReachable != false else {
                return .init(text: "Nicht erreichbar", state: .blocked)
            }
            return .init(text: "Erreichbar", state: .available)
        case .api:
            guard model.helper != nil else { return .init(text: "Status nicht verfügbar") }
            guard let jamfActivity else { return .init(text: "Noch kein API-Abruf") }
            return .init(text: jamfActivity.description,
                         state: jamfActivity.result == .succeeded ? nil : .warning)
        case .cloud:
            if let active = fill?.activeDownloads, active > 0 {
                return .init(text: active == 1 ? "1 aktiver Download" : "\(active.formatted()) aktive Downloads")
            }
            return .init(text: "Quelle der Pakete")
        }
    }

    private var details: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(selection.title).font(.headline).accessibilityAddTraits(.isHeader)
                            Text(selection.role).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: selection.symbol).font(.title3)
                            .foregroundStyle(Color.accentColor).frame(width: 27)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 8)
                    if selection == .gateway {
                        gatewayControl
                    } else if selection == .cache {
                        Button(action: showPackages) {
                            Label("Pakete verwalten", systemImage: "shippingbox")
                        }
                        .help("Öffnet Messwerte → Pakete mit aktivem Cache-Filter")
                    }
                }
                Divider()
                nodeDetails
            }
            .padding(5)
        }
        .id(selection)
    }

    @ViewBuilder private var nodeDetails: some View {
        switch selection {
        case .clients:
            facts([("HTTPS-Adresse", endpoint ?? "—"), ("Laufende Abrufe", count(activeClients))])
        case .gateway:
            facts([("HTTPS-Adresse", endpoint ?? "—"), ("Zertifikat gültig bis",
                  model.gateway?.tlsIdentity?.certificate?.validUntil.formatted(date: .abbreviated, time: .omitted) ?? "—"),
                  ("Laufende Abrufe", count(activeClients))])
            if let warning = model.tlsWarning, warning != .inactive || model.gateway?.gatewayAvailability == nil {
                Label(warning.detail, systemImage: warning.blocksHTTPS ? "xmark.circle" : "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(warning.blocksHTTPS ? Color.red : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("TLS-Einstellungen öffnen", action: showTLS).buttonStyle(.link)
            }
            if model.gatewayPause?.isManaged == true && model.gatewayPause?.managedPaused == nil {
                Text("Der verwaltete Wert für die Pause ist ungültig.").foregroundStyle(.orange)
            }
            if let message = model.gatewayPauseMessage {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            if let gateway = model.gateway {
                DisclosureGroup("Technische Details") {
                    VStack(spacing: 8) {
                        LabeledContent("Gateway-UID", value: String(gateway.uid))
                        if let reachable = gateway.helperReachable {
                            LabeledContent("Helper-Socket", value: reachable ? "Erreichbar" : "Nicht erreichbar")
                        }
                        if let cache = gateway.cache {
                            LabeledContent("HTTPS", value: cache.tls ? "Aktiv" : "Inaktiv")
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.callout)
            }
        case .cache:
            facts([("Pakete im Cache", count(inventory?.cachedPackages)),
                   ("Cache-Grösse", bytes(inventory?.cachedPackageBytes)),
                   ("Freier Speicher", bytes(model.gateway?.cache?.availableBytes))])
        case .helper:
            facts([("Status", reading(.helper).text), ("Aktive Cache-Fills", count(fill?.active)),
                   ("Anstehende Cache-Fills", count(fill?.queued))])
            if let helper = model.helper {
                DisclosureGroup("Technische Details") {
                    VStack(spacing: 8) {
                        LabeledContent("Helper-UID", value: String(helper.uid))
                        if let limit = helper.fillLimit {
                            LabeledContent("Max. parallele Cache-Fills", value: limit.effective.formatted())
                            Text("Begrenzt gleichzeitig laufende Abrufe von JCDS zum lokalen Cache.")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.callout)
            }
        case .api:
            facts([("Letzter API-Versuch", jamfActivity?.observedAt.formatted(date: .abbreviated, time: .standard) ?? "—"),
                   ("Ergebnis", reading(.api).text),
                   ("Authentifizierung", jamfActivity?.authenticationDescription ?? "—")])
            Text("Zeigt die Jamf Pro API-Aktivität beobachteter Cache-Fills. Cache-Treffer werden lokal bedient.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Jamf-Einstellungen öffnen", action: showJamf).buttonStyle(.link)
        case .cloud:
            facts([("Laufende Downloads von JCDS", count(fill?.activeDownloads))])
        }
    }

    private func facts(_ items: [(String, String)]) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ForEach(items, id: \.0) { title, value in
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    Text(value).font(.callout.weight(.medium)).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityValue(value)
                .accessibilityAddTraits(.isStaticText)
            }
        }
    }

    @ViewBuilder private var gatewayControl: some View {
        if let policy = model.gatewayPause {
            if policy.isManaged {
                Label("Pause durch MDM verwaltet", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
            } else if model.updatingGatewayPause || model.gateway?.gatewayAvailability == .draining {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Cache-Status wird geändert")
            } else if policy.isPaused {
                Button {
                    Task { await model.setGatewayPaused(false) }
                } label: {
                    Label("Cache fortsetzen", systemImage: "play.fill")
                }
                .disabled(!model.canChangeGatewayPause)
            } else {
                Button { confirmPause = true } label: {
                    Label("Cache pausieren …", systemImage: "pause")
                }
                .disabled(!model.canChangeGatewayPause)
            }
        }
    }

    private func bytes(_ value: Int64?) -> String { value?.formatted(.byteCount(style: .file)) ?? "—" }

    private func count(_ value: Int?) -> String { value?.formatted() ?? "—" }
}

private extension JamfPackageActivity {
    var description: String {
        switch result {
        case .succeeded: operation == .catalog ? "Paketliste erhalten" : "Paket-URL erhalten"
        case .notFound: "Paket nicht gefunden"
        case .accessDenied: "Jamf-Zugriff verweigert"
        case .timedOut: "Zeitüberschreitung"
        case .unavailable: "Jamf Pro API nicht erreichbar"
        case .invalidResponse: "Ungültige API-Antwort"
        case .rejectedDestination: "Download-Host abgelehnt"
        }
    }

    var authenticationDescription: String {
        switch authentication {
        case .reusedToken: "Token wiederverwendet"
        case .requestedToken: "OAuth-Token angefordert"
        case nil: "—"
        }
    }
}
