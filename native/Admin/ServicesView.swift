import Charts
import PlatformIPC
import SwiftUI

struct ServicesView: View {
    let model: LiveMeasurements
    @Binding var selection: ServiceNode
    @Binding var range: ObservationRange
    let showTLS: () -> Void
    let showJamf: () -> Void
    let showNetwork: () -> Void
    let showPackages: () -> Void
    let readDiagnostics: (ObservationRange?) async throws -> ServiceDiagnostics?
    @State private var confirmPause = false
    @State private var showsFlowHelp = false
    @State private var diagnostics: ServiceDiagnostics?
    @State private var loadedRange: ObservationRange?
    @State private var diagnosticsFailed = false

    private var endpoint: String? { SetupEvidence(gateway: model.gateway, helper: model.helper).endpoint }
    private var fill: FillMetrics? { model.gateway?.cache?.helper }
    private var activeClients: Int? { model.gateway?.cache?.traffic?.activeDownloads }
    private var jamfActivity: JamfPackageActivity? { model.helper?.jamfPackageActivity }
    private var cloudRange: ObservationRange? { selection == .cloud ? range : nil }
    private var activeCacheSettings: CacheSettingsSnapshot? {
        guard let settings = model.helper?.settings, settings.active[CacheSetting.cacheRoot.rawValue] != nil else { return nil }
        return settings
    }
    private var quota: Int64? { activeCacheSettings?.active[CacheSetting.maximumCacheBytes.rawValue]?.integer }
    private var quotaIsManaged: Bool {
        let key = CacheSetting.maximumCacheBytes.rawValue
        guard let settings = activeCacheSettings, let quota else { return false }
        return settings.forced.contains(key) && settings.managed[key]?.integer == quota
    }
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
                        HStack {
                            Text("Paketverteilung").font(.headline).accessibilityAddTraits(.isHeader)
                            Spacer()
                            Button("Datenfluss erklären", systemImage: "questionmark.circle") { showsFlowHelp.toggle() }
                                .labelStyle(.iconOnly)
                                .help("Datenfluss erklären")
                                .popover(isPresented: $showsFlowHelp, arrowEdge: .bottom) { ServiceFlowHelp() }
                        }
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
        .task(id: cloudRange) {
            let requestedRange = cloudRange
            while !Task.isCancelled {
                let result = try? await readDiagnostics(requestedRange)
                guard !Task.isCancelled else { return }
                diagnosticsFailed = result == nil
                if let result {
                    diagnostics = result
                    loadedRange = requestedRange
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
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
        case .live where model.gateway?.downloadAuthentication?.blocksPackages == true:
            return .init(text: "Paketabrufe blockiert", state: .blocked)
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
            return cacheReading
        case .helper:
            if model.helper?.cacheFolderIssue != nil { return .init(text: "Start blockiert", state: .blocked) }
            if model.state == .loading { return .init(text: "Wird geprüft …", state: .waiting) }
            guard model.helper != nil, model.gateway?.helperReachable != false else {
                return .init(text: "Nicht erreichbar", state: .blocked)
            }
            return .init(text: "Erreichbar", state: .available)
        case .api:
            guard model.helper != nil else { return .init(text: "Status nicht verfügbar", state: .unknown) }
            guard let jamfActivity else { return .init(text: "Noch kein API-Abruf", state: .unknown) }
            return jamfActivity.reading
        case .cloud:
            return cloudReading
        }
    }

    private var cacheReading: ServiceReading {
        if model.cacheFolderIssue != nil { return .init(text: "Cache-Ordner blockiert", state: .blocked) }
        guard let cache = model.gateway?.cache, let free = cache.availableBytes else {
            return .init(text: "Speicherstatus unbekannt", state: model.state == .loading ? .waiting : .unknown)
        }
        let reserve = cache.minimumFreeBytes
        if free < reserve { return .init(text: "Unter der Mindestreserve", state: .blocked) }
        if free - reserve <= max(1_000_000_000, reserve / 10) {
            return .init(text: "Wenig freier Speicher", state: .warning)
        }
        if !diagnosticsFailed, diagnostics?.recentStorageRejection != nil {
            return .init(text: "Download kürzlich abgelehnt", state: .warning)
        }
        return .init(text: "Bereit", state: .available)
    }

    private var cloudReading: ServiceReading {
        if diagnosticsFailed { return .init(text: "Status nicht verfügbar", state: .unknown) }
        guard let diagnostics else { return .init(text: "Wird geladen …", state: .waiting) }
        if let transfer = diagnostics.lastTransfer { return transfer.reading }
        if let active = fill?.activeDownloads, active > 0 {
            return .init(text: "Download läuft", state: .waiting)
        }
        return .init(text: "Noch kein Download", state: .unknown)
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
            if let authentication = model.gateway?.downloadAuthentication {
                GatewayDownloadAuthentication(auth: authentication)
                if authentication.blocksPackages {
                    Label(authentication.policy.invalidProfile
                          ? "Der MDM-Wert für die Download-Anmeldung ist ungültig."
                          : "Download-Zugangsdaten fehlen oder der Systemschlüsselbund ist nicht verfügbar.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Button("Netzwerkeinstellungen öffnen", action: showNetwork).buttonStyle(.link)
                }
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
            cacheDetails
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
            cloudDetails
        }
    }

    private var cacheDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            ServiceStateLabel(LocalizedStringKey(cacheReading.text), cacheReading.state ?? .unknown)
                .font(.callout.weight(.medium))
            facts([("Pakete im Cache", count(diagnostics?.cachedPackages)),
                   ("Cache-Grösse", bytes(diagnostics?.cachedBytes)),
                   ("Freier Speicher", bytes(model.gateway?.cache?.availableBytes)),
                   ("Mindestreserve", bytes(model.gateway?.cache?.minimumFreeBytes))])
            if let quota {
                if let used = diagnostics?.cachedBytes {
                    ProgressView(value: min(Double(used), Double(quota)), total: Double(quota)) {
                        quotaLabel
                    } currentValueLabel: {
                        Text("\(quotaBytes(used)) von \(quotaBytes(quota))")
                    }
                    .accessibilityValue("\(quotaBytes(used)) von \(quotaBytes(quota))")
                } else {
                    LabeledContent { Text(quotaBytes(quota)) } label: { quotaLabel }
                }
            } else if activeCacheSettings != nil {
                Text("Keine Quota konfiguriert").foregroundStyle(.secondary)
            } else {
                Text("Quota nicht verfügbar").foregroundStyle(.secondary)
            }
            if let rejection = diagnostics?.recentStorageRejection, !diagnosticsFailed {
                Text("Ein Cache-Fill wurde wegen Platzmangels abgelehnt · \(rejection.formatted(.observabilityDateTime))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if diagnosticsFailed {
                Text("Der Paketbestand konnte nicht aktualisiert werden.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    private var quotaLabel: some View {
        Label {
            Text(quotaIsManaged ? "Quota · Durch MDM verwaltet" : "Quota")
        } icon: {
            Image(systemName: quotaIsManaged ? "lock" : "internaldrive")
        }
    }

    private var cloudDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let transfer = diagnostics?.lastTransfer {
                ServiceStateLabel(LocalizedStringKey(transfer.reading.text), transfer.reading.state ?? .unknown)
                    .font(.callout.weight(.medium))
            }
            facts([("Laufende Downloads von JCDS", count(fill?.activeDownloads)),
                   ("Letzter Download-Versuch", diagnostics?.lastTransfer?.time.formatted(date: .abbreviated, time: .standard) ?? "—"),
                   ("HTTP-Status von JCDS", diagnostics?.lastTransfer?.httpStatus.map(String.init) ?? "—")])
            Divider()
            HStack {
                Text("JCDS-Downloadverlauf").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Zeitraum des JCDS-Downloadverlaufs", selection: $range) {
                    ForEach(ObservationRange.allCases) { value in Text(value.rawValue).tag(value) }
                }
                .pickerStyle(.menu).labelsHidden().fixedSize()
            }
            if diagnosticsFailed {
                Text("Der Downloadverlauf konnte nicht aktualisiert werden.").font(.caption).foregroundStyle(.secondary)
            }
            if loadedRange == range, let history = diagnostics?.upstreamHistory {
                UpstreamHistoryChart(history: history)
                    .id(range)
            } else if !diagnosticsFailed {
                ProgressView("Downloadverlauf wird geladen …")
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        }
    }

    private func quotaBytes(_ bytes: Int64) -> String {
        let gibibytes = Double(bytes) / 1_073_741_824
        return "\(gibibytes.formatted(.number.precision(.fractionLength(0...2)))) GiB"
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
    var reading: ServiceReading {
        let state: ServiceStateLabel.State = switch result {
        case .succeeded: .available
        case .accessDenied, .unavailable: .blocked
        case .notFound, .timedOut, .invalidResponse, .rejectedDestination: .warning
        }
        return .init(text: description, state: state)
    }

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

private extension ServiceDiagnostics.Transfer {
    var reading: ServiceReading {
        if verified { return .init(text: "Letzter Download erfolgreich", state: .available) }
        switch failure {
        case .connection: return .init(text: "JCDS-Verbindung fehlgeschlagen", state: .blocked)
        case .timeout: return .init(text: "JCDS-Zeitüberschreitung", state: .warning)
        case .storage: return .init(text: "Speichern fehlgeschlagen", state: .warning)
        case .verification: return .init(text: "Paketprüfung fehlgeschlagen", state: .blocked)
        case .http, nil:
            if let httpStatus, !(200..<300).contains(httpStatus) {
                return .init(text: "JCDS-Download · HTTP \(httpStatus)", state: .blocked)
            }
            return .init(text: "Letzter Download fehlgeschlagen", state: .blocked)
        }
    }
}

private struct UpstreamHistoryChart: View {
    let history: ServiceDiagnostics.History
    @State private var selection = ChartIntervalSelection()

    private var intervalSeconds: TimeInterval { Double(history.intervalMinutes * 60) }

    private var readout: String? {
        guard let time = selection.time, let sample = history.samples.first(where: { start(of: $0) == time }) else { return nil }
        return "\(time.formatted(.observabilityDateTime)) · \(sample.verified.formatted()) verifiziert · \(sample.failed.formatted()) fehlgeschlagen · \(byteCount(sample.bytes)) geladen"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent("Von JCDS geladen", value: byteCount(history.bytes))
                .font(.callout.weight(.medium))
            if history.samples.isEmpty {
                Text("Keine abgeschlossenen JCDS-Downloads im Zeitraum.").font(.callout).foregroundStyle(.secondary)
            } else {
                Text(history.intervalMinutes == 1_440 ? "Downloads pro Tag" : "Downloads pro \(history.intervalMinutes) Min.")
                    .font(.caption).foregroundStyle(.secondary)
                chart
                HStack(spacing: 16) {
                    Label("\(history.verified.formatted()) verifiziert", systemImage: "checkmark.circle")
                        .foregroundStyle(.blue)
                    Label("\(history.failed.formatted()) fehlgeschlagen", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                .font(.caption)
                ChartIntervalReadout(text: readout, pinned: selection.pinned != nil)
            }
        }
    }

    private var chart: some View {
        let peak = history.samples.reduce(0) { max($0, $1.verified + $1.failed) }
        return Chart {
            ForEach(history.samples) { sample in
                if sample.verified > 0 { bars(sample, startCount: 0, count: sample.verified, color: .blue, label: "Verifiziert") }
                if sample.failed > 0 {
                    bars(sample, startCount: sample.verified, count: sample.failed, color: .orange, label: "Fehlgeschlagen")
                }
            }
            if let time = selection.time {
                RuleMark(x: .value("Auswahl", time)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
        .chartTimelineAxes(timeDomain: history.interval.start...history.interval.end,
                           usesDateLabels: history.interval.duration > 86_400, peak: peak)
        .modifier(ChartIntervalInteraction(selection: $selection, times: history.samples.map { start(of: $0) },
                                           bucketDuration: intervalSeconds, readout: readout))
        .frame(height: 166)
        .accessibilityLabel("Verifizierte und fehlgeschlagene JCDS-Downloads im Zeitverlauf")
    }

    private func bars(_ sample: ServiceDiagnostics.Interval, startCount: Int, count: Int,
                      color: Color, label: LocalizedStringKey) -> some ChartContent {
        RectangleMark(xStart: .value("Beginn", start(of: sample)),
                      xEnd: .value("Ende", min(sample.start.addingTimeInterval(intervalSeconds), history.interval.end)),
                      yStart: .value("Anzahl", startCount), yEnd: .value("Anzahl", startCount + count))
            .foregroundStyle(color.opacity(0.85))
            .accessibilityLabel(label)
            .accessibilityValue(count.formatted())
    }

    private func start(of sample: ServiceDiagnostics.Interval) -> Date { max(history.interval.start, sample.start) }

    private func byteCount(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
}

private struct GatewayDownloadAuthentication: View {
    let auth: DownloadAuthenticationStatus

    var body: some View {
        let state = rotationStatus
        LabeledContent("Download-Anmeldung", value: auth.policy.required ? "Erforderlich" : "Ausgeschaltet")
        LabeledContent("Zugangsdaten-Rotation") {
            VStack(alignment: .trailing, spacing: 3) {
                if let symbol = state.symbol {
                    Label(state.title, systemImage: symbol).foregroundStyle(state.tint)
                } else {
                    Text(state.title).foregroundStyle(state.tint)
                }
                if let detail = state.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Zugangsdaten-Rotation")
        .accessibilityValue([state.title, state.detail].compactMap { $0 }.joined(separator: ", "))
    }

    private var rotationStatus: (title: String, detail: String?, symbol: String?, tint: Color) {
        switch DownloadRotationPhase(auth) {
        case .prepared:
            return ("Neues Paar vorbereitet", nil, "clock", .primary)
        case .overlap(let until, let verifiedAt):
            let deadline = "Übergangsfrist bis \(timestamp(until))"
            if let verifiedAt {
                return ("Paketabruf bestätigt · \(timestamp(verifiedAt))", deadline, "checkmark.circle", .green)
            }
            let title = auth.policy.required ? "Wartet auf vollständigen Paketabruf" : "Übergangsfrist läuft"
            return (title, deadline, "clock", .primary)
        case nil:
            guard let result = auth.lastRotation else { return ("Keine laufende Rotation", nil, nil, .secondary) }
            let title = switch result.outcome {
            case .revoked: "Abgeschlossen"
            case .expired: result.verifiedAt == nil ? "Abgelaufen ohne bestätigten Abruf" : "Abgelaufen · Abruf bestätigt"
            case .replacedImmediately: "Sofort ersetzt"
            }
            return (title, timestamp(result.endedAt), nil, .secondary)
        }
    }

    private func timestamp(_ date: Date) -> String {
        date.formatted(.dateTime.day().month().hour().minute())
    }
}
