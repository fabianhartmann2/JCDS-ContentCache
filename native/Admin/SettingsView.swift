import PlatformIPC
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    let model: AdminPreferences
    @Bindable var navigation: AdminNavigation
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $navigation.settingsPane) {
                ForEach(PreferencePane.allCases) { tab in
                    Tab(tab.rawValue, systemImage: tab.symbol, value: tab) {
                        PreferenceForm(pane: tab, model: model)
                    }
                }
            }
            Divider()
            HStack(spacing: 12) {
                if let step = navigation.setupReturnStep {
                    Button("Zurück zur Einrichtung") {
                        openWindow(id: "monitor")
                        navigation.openSetup(at: step)
                    }
                }
                SettingsFeedback(model: model)
                Spacer(minLength: 12)
                Button("Verwerfen", action: model.discard)
                    .disabled(!model.hasChanges || model.saving || model.current?.phase == .applying)
                Button("Übernehmen") { Task { await model.save() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSave)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 640, idealWidth: 740, minHeight: 480, idealHeight: 630)
    }
}

private struct PreferenceForm: View {
    let pane: PreferencePane
    let model: AdminPreferences

    var body: some View {
        Form {
            if pane == .tls { TLSStatusSection(model: model) }
            ForEach(pane.groups) { group in
                Section {
                    ForEach(group.keys) { key in
                        PreferenceRow(key: key, model: model)
                        if key == .jamfClientID { JamfCredentialRow(model: model) }
                        if key == .jamfTokenPath { JamfConnectionTestRow(model: model) }
                        if key == .metricsWebhookEnabled { WebhookURLRow(model: model) }
                        if key == .tsoWorkaroundEnabled {
                            LabeledContent("TSO in macOS", value: model.current?.systemTSOEnabled.map {
                                $0 ? "Aktiv" : "Deaktiviert"
                            } ?? "Nicht verfügbar")
                        }
                    }
                } header: {
                    Text(group.title)
                } footer: {
                    if pane == .jamf && group.keys.contains(.jamfBaseURL) {
                        DistributionPointGuideLink("Jamf-API-Client einrichten", destination: .apiClient)
                    }
                }
                if pane == .network && group.keys.contains(.listenPort) {
                    DownloadAuthenticationSettings(model: model)
                }
                if pane == .jamf && group.keys.contains(.jamfBaseURL) {
                    JamfDistributionPointsSection(model: model)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct WebhookURLRow: View {
    let model: AdminPreferences
    @State private var editing = false
    @State private var url = ""
    @FocusState private var focused: Bool

    var body: some View {
        LabeledContent("Webhook-URL") {
            HStack {
                Text(status).foregroundStyle(.secondary)
                if !model.webhookURLIsManaged {
                    Button("Bearbeiten …") { editing = true }
                        .disabled(!model.reachable || model.saving || model.current?.phase == .applying)
                }
            }
        }
        .sheet(isPresented: $editing, onDismiss: { url = "" }) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Webhook-URL").font(.headline)
                SecureField("HTTPS-URL", text: $url)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                Text("Signierte URLs können Zugangsdaten enthalten. Die gespeicherte URL bleibt verborgen.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    if model.current?.webhookURLConfigured == true {
                        Button("Entfernen", role: .destructive) {
                            editing = false
                            Task { await model.saveWebhookURL("") }
                        }
                    }
                    Spacer()
                    Button("Abbrechen", role: .cancel) { editing = false }
                    Button("Speichern") {
                        let value = url
                        editing = false
                        Task { await model.saveWebhookURL(value) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.webhookURLIsManaged)
                }
            }
            .padding(20)
            .frame(width: 425)
            .defaultFocus($focused, true)
        }
    }

    private var status: String {
        if model.webhookURLIsInvalid { return "Ungültiger Profilwert" }
        if model.webhookURLIsManaged { return "Von MDM erzwungen" }
        return model.current?.webhookURLConfigured == true ? "Gespeichert" : "Nicht konfiguriert"
    }
}

struct JamfConnectionTestRow: View {
    let model: AdminPreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Authentifizierung testen") { Task { await model.testJamf() } }
                    .disabled(!model.canTestJamf)
                if model.testingJamf {
                    ProgressView().controlSize(.small).accessibilityLabel("Jamf-Authentifizierung wird geprüft")
                }
            }
            if model.hasUnsavedJamfConnectionSettings {
                Text("Wähle «Übernehmen», um die geänderte Jamf-Verbindung zu testen.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let result = model.jamfTestResult {
                Label(message(result), systemImage: result == .authenticated ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(result == .authenticated ? Color.green : Color.secondary)
            } else {
                Text("Verwendet die gespeicherte Jamf-Verbindung.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func message(_ result: JamfAuthenticationResult) -> String {
        switch result {
        case .authenticated: "Jamf Pro hat die Zugangsdaten akzeptiert."
        case .configuration: "Prüfe die gespeicherten Jamf-Einstellungen."
        case .credentials: "Client-ID oder Client-Secret fehlt oder wurde abgelehnt."
        case .timeout: "Jamf Pro hat nicht rechtzeitig geantwortet."
        case .unavailable: "Jamf Pro ist derzeit nicht erreichbar."
        case .invalidResponse: "Jamf Pro hat eine unerwartete Antwort gesendet."
        }
    }
}

private struct JamfCredentialRow: View {
    let model: AdminPreferences
    @State private var accountForEntry: String?
    @State private var isEnteringSecret = false

    var body: some View {
        let account = model.displayed(.jamfClientID)
        Group {
            LabeledContent("Client-Secret") {
                if model.credentialIsManaged {
                    Label(model.current?.credentialSource == .managed ? "Von MDM erzwungen" : "Ungültiger MDM-Wert",
                          systemImage: "lock.fill")
                } else {
                    Text(model.current?.credentialSource == .systemKeychain ? "Im Systemschlüsselbund" : "Nicht hinterlegt")
                        .foregroundStyle(.secondary)
                    Button(model.current?.credentialSource == .systemKeychain ? "Ändern …" : "Hinterlegen …") {
                        accountForEntry = account
                        isEnteringSecret = true
                    }
                    .disabled(account.isEmpty || !model.reachable || model.saving)
                }
            }
            if account.isEmpty { Text("Gib zuerst die Jamf-Client-ID ein.").foregroundStyle(.secondary) }
        }
        .sheet(isPresented: $isEnteringSecret) {
            if let accountForEntry {
                SecretEntry(account: accountForEntry) { secret in
                    Task { await model.saveSecret(secret, account: accountForEntry) }
                }
            }
        }
    }
}

private struct SecretEntry: View {
    let account: String
    let save: (Data) -> Void
    @State private var secret = ""
    @FocusState private var secretFocused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Jamf Client-Secret").font(.headline)
            Text("Das Secret wird für diese Client-ID im Systemschlüsselbund hinterlegt.").foregroundStyle(.secondary)
            Text(account).font(.callout).textSelection(.enabled)
            SecureField("Client-Secret", text: $secret)
                .textFieldStyle(.roundedBorder)
                .focused($secretFocused)
            HStack {
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }
                Button("Im Schlüsselbund speichern") {
                    let bytes = Data(secret.utf8)
                    secret.removeAll()
                    save(bytes)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!CacheSettingsClient.validSecret(Data(secret.utf8), account: account))
            }
        }
        .padding(20)
        .frame(width: 440)
        .defaultFocus($secretFocused, true)
    }
}

struct TLSStatusSection: View {
    let model: AdminPreferences
    @State private var exporting = false
    @State private var document: CSRDocument?
    @State private var working = false
    @State private var message: String?

    var body: some View {
        Section("Zertifikatsstatus") {
            if let status = model.tlsIdentity {
                LabeledContent("Aktiver Hostname", value: status.activeHostname ?? "–")
                if status.desiredHostname != status.activeHostname || status.change != nil {
                    LabeledContent("Gewünschter Hostname", value: status.desiredHostname ?? "–")
                }
                LabeledContent("HTTPS", value: availability(status))
                if let certificate = status.certificate {
                    LabeledContent("Identität", value: source(certificate.source))
                    LabeledContent("Gültig bis") {
                        Text(certificate.validUntil, format: .dateTime.day().month(.wide).year().hour().minute())
                    }
                    if let subject = certificate.subject {
                        LabeledContent("Zertifikatssubjekt", value: subject)
                    }
                    LabeledContent("SHA-256") {
                        Text(certificate.fingerprint).textSelection(.enabled).multilineTextAlignment(.trailing)
                    }
                }
                if let change = status.change {
                    Label(changeDescription(change), systemImage: change == .awaitingCertificate ? "clock" : "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                if let names = status.missingDNSNames, !names.isEmpty {
                    LabeledContent("Fehlende SANs", value: names.joined(separator: ", "))
                }
            } else {
                Text("Zertifikatsstatus nicht verfügbar. Prüfe den Gateway unter «Dienste».")
                    .foregroundStyle(.secondary)
            }
        }

        Section("Zertifikatsanfrage (CSR)") {
            if let request = model.tlsIdentity?.request {
                if let commonName = request.commonName {
                    LabeledContent("Common Name", value: commonName)
                }
                if !request.dnsNames.isEmpty {
                    LabeledContent("DNS-Namen", value: request.dnsNames.joined(separator: ", "))
                }
                LabeledContent("Erstellt") {
                    Text(request.createdAt, format: .dateTime.day().month(.abbreviated).year().hour().minute())
                }
            }
            HStack {
                Button("CSR exportieren …") { Task { await export() } }
                Button("CSR neu erzeugen") { Task { await regenerate() } }
                if working { ProgressView().controlSize(.small).accessibilityLabel("CSR wird vorbereitet") }
            }
            .disabled(working || model.tlsIdentity?.change == .invalidNames || model.tlsIdentity == nil)
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .fileExporter(isPresented: $exporting, document: document,
                      contentType: CSRDocument.type, defaultFilename: "jcds-cache") { result in
            if case .failure(let error) = result { message = error.localizedDescription }
        }
    }

    private func export() async {
        working = true
        message = nil
        defer { working = false }
        do {
            document = CSRDocument(data: try await model.csr().pem)
            exporting = true
        } catch {
            message = error.localizedDescription
        }
    }

    private func regenerate() async {
        working = true
        message = nil
        defer { working = false }
        do {
            try await model.regenerateCSR()
            message = "CSR mit dem vorhandenen Schlüssel neu erstellt."
        } catch {
            message = error.localizedDescription
        }
    }

    private func availability(_ status: TLSIdentityStatus) -> String {
        switch model.gatewayAvailability {
        case .paused:
            if !model.reachable { "Pausiert" }
            else if model.current?.forced.contains(CacheSettingsChange.gatewayPausedKey) == true { "Durch MDM pausiert" }
            else { "Lokal pausiert" }
        case .draining: "Pause wird vorbereitet · laufende Anfragen enden"
        case .expired: "Zertifikat abgelaufen"
        case nil: status.isServing ? "Aktiv" : "Nicht aktiv"
        }
    }

    private func changeDescription(_ change: TLSIdentityStatus.Change) -> String {
        switch change {
        case .awaitingCertificate: "Wartet auf passendes Zertifikat"
        case .invalidCertificate: "Bereitgestelltes Zertifikat konnte nicht geprüft werden."
        case .invalidNames: "Prüfe Hostname und SANs im Konfigurationsprofil."
        case .requestUnavailable: "CSR konnte nicht erzeugt werden. Prüfe den Systemschlüsselbund."
        }
    }

    private func source(_ source: TLSIdentityStatus.Certificate.Source) -> String {
        switch source {
        case .bootstrap: "Selbstsigniertes Startzertifikat"
        case .local: "Lokales Zertifikat"
        case .managed:
            if model.current != nil && !model.isForced(.tlsCertificateSHA256) && !model.isForced(.tlsCertificateBundlePEMBase64) {
                "Letztes MDM-Zertifikat bis zum Ablauf"
            } else {
                "Von MDM bereitgestellt"
            }
        case .retained: "Letztes MDM-Zertifikat bis zum Ablauf"
        }
    }
}

private struct CSRDocument: FileDocument {
    static let type = UTType(filenameExtension: "csr") ?? .data
    static let readableContentTypes = [type]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct PreferenceRow: View {
    let key: CacheSetting
    let model: AdminPreferences

    var body: some View {
        let spec = key.spec
        let forced = model.isForced(key)
        let pending = model.isEdited(key)
        let actual = model.current?.active[key.rawValue]
        VStack(alignment: .leading, spacing: 5) {
            LabeledContent {
                if forced {
                    Text(displayValue(model.displayed(key)))
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                } else {
                    Group {
                        if key == .cacheRoot {
                            CacheDirectoryInput(path: Binding(get: { model.displayed(key) }, set: { model.set(key, to: $0) }))
                        } else {
                            PreferenceInput(key: key, model: model)
                        }
                    }
                    .disabled(!model.reachable || model.saving || model.current?.phase == .applying)
                }
            } label: {
                Text(spec.title)
                if forced {
                    Label("Von MDM erzwungen", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(pending ? "Ungespeicherte Änderung" : model.hasLocal(key) ? "Lokal" : "Standard")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let hint = spec.hint {
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
            if model.current?.invalidKeys.contains(key.rawValue) == true || ((pending || forced) && model.hasInvalidInput(key)) {
                Label(forced ? "Ungültiger Profilwert" : "Ungültige Eingabe", systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.red)
            }
            if key != .tsoWorkaroundEnabled && (pending || (forced && spec.display(actual) != model.displayed(key))) {
                LabeledContent("Aktiv", value: displayValue(spec.display(actual)))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: forced ? .combine : .contain)
        .contextMenu {
            if !forced, model.reachable, model.hasLocal(key) || pending {
                Button("Standardwert verwenden") { model.useDefault(key) }
            }
        }
    }

    private func displayValue(_ text: String) -> String {
        guard !text.isEmpty else { return "—" }
        if key == .metricsPackageInventory { return Self.choiceLabel(text) }
        if key == .metricsWebhookAuthMode { return text == "hmac" ? "HMAC-SHA256" : "Keine zusätzliche Signatur" }
        if case .toggle = key.spec.control, let enabled = Bool(text) { return enabled ? "Ein" : "Aus" }
        return key.spec.unit.map { text + " " + $0 } ?? text
    }

    static func choiceLabel(_ value: String) -> String {
        switch value {
        case "minimal": "Minimal"
        case "detailed": "Detailliert"
        case "none": "Kein Inventar"
        case "summary": "Zusammenfassung"
        case "full": "Vollständig"
        default: value
        }
    }
}

private struct CacheDirectoryInput: View {
    @Binding var path: String
    @State private var choosing = false
    @State private var errorMessage = ""
    @State private var showsError = false

    var body: some View {
        HStack(spacing: 8) {
            TextField("Cache-Ordner", text: $path)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 170, idealWidth: 260, maxWidth: 300)
            Button("Auswählen …") { choosing = true }
                .accessibilityLabel("Cache-Ordner auswählen")
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let directory):
                let hasAccess = directory.startAccessingSecurityScopedResource()
                defer { if hasAccess { directory.stopAccessingSecurityScopedResource() } }
                path = directory.standardizedFileURL.path
            case .failure(let error):
                errorMessage = error.localizedDescription
                showsError = true
            }
        }
        .fileDialogDefaultDirectory(path.hasPrefix("/") ? URL(filePath: path, directoryHint: .isDirectory) : nil)
        .alert("Ordner konnte nicht ausgewählt werden", isPresented: $showsError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }
}

private struct PreferenceInput: View {
    let key: CacheSetting
    let model: AdminPreferences

    var body: some View {
        let spec = key.spec
        let value = Binding(get: { model.displayed(key) }, set: { model.set(key, to: $0) })
        switch spec.control {
        case .toggle:
            Toggle(spec.title, isOn: Binding(get: { value.wrappedValue == "true" }, set: { value.wrappedValue = String($0) }))
                .toggleStyle(.switch).labelsHidden()
        case .text, .multiline, .list, .commaSeparatedList:
            TextField(spec.title, text: value, axis: .vertical)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .frame(minWidth: 195, idealWidth: 300, maxWidth: 345)
        case .number, .byteSize:
            HStack(spacing: 6) {
                TextField([spec.title, spec.unit].compactMap { $0 }.joined(separator: ", "), text: value)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 110)
                if let unit = spec.unit { Text(unit).foregroundStyle(.secondary).accessibilityHidden(true) }
            }
        case .choice(let options):
            Picker(spec.title, selection: value) {
                ForEach(options, id: \.self) { option in
                    Text(key == .metricsWebhookAuthMode
                         ? (option == "hmac" ? "HMAC-SHA256" : "Keine zusätzliche Signatur")
                         : PreferenceRow.choiceLabel(option)).tag(option)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 270)
        }
    }
}

private struct SettingsFeedback: View {
    let model: AdminPreferences

    var body: some View {
        if model.saving {
            ProgressView("Änderungen werden übermittelt …").controlSize(.small)
        } else if model.current?.phase == .applying {
            ProgressView("Gateway und Helper übernehmen die Konfiguration …").controlSize(.small)
        } else {
            Label(title, systemImage: symbol).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var title: String {
        if let message = model.message { return message }
        if !model.reachable { return "Einstellungsdienst nicht erreichbar" }
        if model.current?.phase == .invalidProfile { return "Profil ungültig · letzte gültige Werte aktiv" }
        if model.current?.phase == .failed { return "Aktivierung fehlgeschlagen · letzte gültige Werte aktiv" }
        if model.hasChanges && !model.canSave { return "Eingaben oder inzwischen erzwungene Felder prüfen" }
        if model.hasChanges { return "Ungespeicherte Änderungen" }
        if model.current?.phase == .unconfigured { return "Cache noch nicht konfiguriert" }
        if !(model.current?.forced.isEmpty ?? true) { return "Konfigurationsprofil aktiv" }
        return "Lokale Konfiguration"
    }

    private var symbol: String {
        if !model.reachable || model.current?.phase == .failed || model.current?.phase == .invalidProfile {
            return "exclamationmark.triangle"
        }
        if model.hasChanges { return "pencil" }
        return "gearshape"
    }
}
