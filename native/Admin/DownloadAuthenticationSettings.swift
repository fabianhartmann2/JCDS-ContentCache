import AppKit
import PlatformIPC
import SwiftUI

struct DownloadAuthenticationSettings: View {
    let model: AdminPreferences
    @State private var sheet: Sheet?
    @State private var pending: Confirmation?
    @State private var credential: DownloadCredential?
    @State private var working = false
    @State private var message: String?

    var body: some View {
        Section {
            if let status = model.downloadAuthentication {
                Toggle("Download-Anmeldung verlangen", isOn: Binding(
                    get: { status.policy.required },
                    set: { pending = $0 ? .require : .disable }
                ))
                .disabled(working || status.policy.isManaged || (!status.policy.required && status.credentials != .available))
                statusLabel(status)
                if status.policy.required, let phase = DownloadRotationPhase(status) {
                    DownloadRotationTimeline(phase: phase) { timelineActions(status) }
                } else {
                    HStack { settingsActions(status) }.disabled(working)
                }
            } else {
                Label("Gateway nicht erreichbar", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            if sheet == nil { feedback }
        } header: {
            Text("Download-Anmeldung")
        } footer: {
            DistributionPointGuideLink("Download-Anmeldung einrichten", destination: .downloadAuthentication)
        }
        .sheet(item: $sheet, onDismiss: { credential = nil; message = nil }) { item in
            workflow(item)
                .alert(pending?.title ?? "", isPresented: confirmsAction, presenting: pending,
                       actions: confirmationButtons, message: { Text($0.message) })
        }
        .alert(pending?.title ?? "", isPresented: Binding(
            get: { sheet == nil && pending != nil }, set: { if !$0 && sheet == nil { pending = nil } }
        ), presenting: pending, actions: confirmationButtons, message: { Text($0.message) })
    }

    private var confirmsAction: Binding<Bool> {
        Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })
    }

    @ViewBuilder private func confirmationButtons(_ item: Confirmation) -> some View {
        Button("Abbrechen", role: .cancel) {}
        Button(item.button, role: item.destructive ? .destructive : nil) { run(item.action) }
    }

    @ViewBuilder private func statusLabel(_ status: DownloadAuthenticationStatus) -> some View {
        if status.policy.invalidProfile {
            Label("Paketabrufe blockiert · Ungültiger MDM-Wert", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        } else if status.blocksPackages {
            Label(status.credentials == .unavailable
                  ? "Paketabrufe blockiert · Systemschlüsselbund nicht verfügbar"
                  : "Paketabrufe blockiert · Zugangsdaten fehlen",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        } else if status.policy.isManaged {
            Label(status.policy.required ? "Anmeldung durch MDM erforderlich" : "Anmeldung durch MDM ausgeschaltet",
                  systemImage: "lock")
                .foregroundStyle(.secondary)
        } else if status.credentials == .unavailable || status.credentials == .missing {
            Label(status.credentials == .unavailable ? "Systemschlüsselbund nicht verfügbar" : "Zugangsdaten fehlen",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder private func settingsActions(_ status: DownloadAuthenticationStatus) -> some View {
        switch status.credentials {
        case .available:
            if status.policy.required {
                Button("Zugangsdaten anzeigen …") { show(.current) }
            } else {
                Button("Einrichtung fortsetzen …") { show(.setup) }
            }
            if DownloadRotationPhase(status) != nil {
                Button("Rotation fortsetzen …") { show(.rotation) }
            } else {
                Button("Zugangsdaten rotieren …") { run(.prepareRotation, opening: .rotation) }
            }
        case .notGenerated, .missing:
            Button(status.credentials == .missing ? "Neue Zugangsdaten erzeugen …" : "Zugangsdaten erzeugen …") {
                run(.generate, opening: .setup)
            }
        case .unavailable: EmptyView()
        }
    }

    private func timelineActions(_ status: DownloadAuthenticationStatus) -> some View {
        let guide = Button("Rotation fortsetzen …") { show(.rotation) }.buttonStyle(.link)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                guide.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                rotationAction(status).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 6) {
                rotationAction(status)
                guide
            }
        }
        .buttonStyle(.bordered)
        .disabled(working)
    }

    @ViewBuilder private func rotationAction(_ status: DownloadAuthenticationStatus) -> some View {
        if status.replacementPrepared {
            Button("Übergangsfrist starten …") { pending = .beginRotation }
        } else {
            Button("Alte Zugangsdaten widerrufen …") { pending = .finishRotation }
                .disabled(status.replacementVerifiedAt == nil)
        }
    }

    private func show(_ item: Sheet) {
        credential = nil
        message = nil
        sheet = item
    }

    private func workflow(_ item: Sheet) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(item.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let status = model.downloadAuthentication {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch item {
                        case .current:
                            credentialSection("Aktuell gültiges Paar", reveal: .reveal)
                        case .setup:
                            setup(status)
                        case .rotation:
                            rotation(status)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.top)
                if item == .setup || item == .rotation { Divider() }
                feedback
                HStack {
                    Button(item == .current ? "Fertig" : "Schliessen") { sheet = nil }
                        .disabled(working)
                    Spacer()
                    if item == .setup, !status.policy.required, !status.policy.isManaged {
                        Button("Anmeldung verlangen …") { pending = .require }
                            .buttonStyle(.borderedProminent)
                            .disabled(working || status.credentials != .available)
                    } else if item == .rotation, status.replacementPrepared {
                        Button("Übergangsfrist starten …") { pending = .beginRotation }
                            .buttonStyle(.borderedProminent).disabled(working)
                    } else if item == .rotation, status.overlapEnds != nil {
                        Button("Alte Zugangsdaten widerrufen …") { pending = .finishRotation }
                            .disabled(working || status.replacementVerifiedAt == nil)
                    }
                }
            } else {
                Text("Gateway nicht erreichbar. Der Vorgang kann später fortgesetzt werden.")
                Button("Schliessen") { sheet = nil }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 660)
        .frame(height: item == .current ? 330 : 570)
    }

    private func setup(_ status: DownloadAuthenticationStatus) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            statusLabel(status)
            Text("Ein Paar gilt für alle HTTPS-Paketabrufe dieses Caches.")
                .foregroundStyle(.secondary)
            credentialSection("1. Zugangsdaten kopieren", reveal: .reveal)
            Divider()
            jamfStep("2. Jamf-Pro-Einträge aktualisieren",
                     instructions: "Wähle für die passenden Einträge im HTTPS-Tab «Benutzername und Passwort» und speichere dieses Paar.")
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                heading("3. Anmeldung verlangen und Paketabruf prüfen")
                if status.policy.required {
                    Label("Anmeldung erforderlich. Führe jetzt eine Paket-Richtlinie auf einem verwalteten Mac aus.",
                          systemImage: "checkmark.circle")
                } else if status.policy.isManaged {
                    Text("Die Anmeldung kann über das MDM-Profil aktiviert werden. Prüfe danach einen Paketabruf mit einer Jamf-Richtlinie.")
                } else {
                    Text("Aktiviere die Anmeldung, sobald die Jamf-Einträge bereit sind. Prüfe danach einen Paketabruf mit einer Jamf-Richtlinie.")
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func rotation(_ status: DownloadAuthenticationStatus) -> some View {
        if status.replacementPrepared {
            heading("1. Neues Paar kopieren")
            Text("Das neue Paar ist vorbereitet und noch nicht gültig. Das bisherige Paar bleibt aktiv.")
                .foregroundStyle(.secondary)
            credentialSection("Vorbereitetes Paar", reveal: .revealReplacement)
            Divider()
            jamfStep("2. Jamf-Änderung vorbereiten",
                     instructions: "Öffne die passenden Einträge. Starte die Übergangsfrist, bevor du das neue Paar in Jamf Pro speicherst.")
            Divider()
            Menu("Weitere Aktionen") {
                Button("Vorbereitetes Paar verwerfen") { run(.discardReplacement) }
                Button("Sofort ersetzen …", role: .destructive) { pending = .replaceImmediately }
            }
            .disabled(working)
        } else if status.overlapEnds != nil {
            rotationSummary(status)
            credentialSection("Neues, bereits gültiges Paar", reveal: .reveal)
            Divider()
            jamfStep("3. Jamf-Einträge aktualisieren und Paket abrufen",
                     instructions: "Speichere das neue Paar in allen passenden Einträgen. Führe auf einem verwalteten Mac einen vollständigen Paketabruf über eine Jamf-Richtlinie aus.")
            if !status.policy.required {
                Label("Die Download-Anmeldung ist ausgeschaltet. Eine Bestätigung ist erst nach der Aktivierung möglich.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        } else {
            Label("Keine laufende Rotation", systemImage: "info.circle")
            Text("In den Einstellungen kannst du eine neue Rotation vorbereiten.").foregroundStyle(.secondary)
        }
    }

    private func rotationSummary(_ status: DownloadAuthenticationStatus) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let until = status.overlapEnds {
                LabeledContent("Altes Paar gültig bis", value: until.formatted(.dateTime.day().month().hour().minute()))
                if let verified = status.replacementVerifiedAt {
                    Label("Neues Paar bestätigt · \(verified.formatted(.dateTime.day().month().hour().minute().second()))",
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("Wartet auf vollständigen Paketabruf mit neuem Paar", systemImage: "clock")
                        .foregroundStyle(.secondary)
                }
            } else {
                Label("Neues Paar vorbereitet", systemImage: "clock").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func credentialSection(_ title: String, reveal: DownloadAuthenticationAction) -> some View {
        heading(title)
        if let credential {
            DownloadCredentialFields(credential: credential).id(credential.username)
        } else {
            Button("Zugangsdaten anzeigen …") { run(reveal) }.disabled(working)
        }
    }

    private func jamfStep(_ title: String, instructions: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(title)
            Text(instructions).foregroundStyle(.secondary)
            HStack {
                if let url = model.distributionPointConsoleURL {
                    Link("Jamf Pro öffnen", destination: url)
                }
                Button("Einträge prüfen") { Task { await model.checkDistributionPoints() } }
                    .disabled(!model.canCheckDistributionPoints)
                if model.checkingDistributionPoints {
                    ProgressView().controlSize(.small).accessibilityLabel("Jamf-Pro-Einträge werden geprüft")
                }
            }
            if let report = model.distributionPointReport, let checked = report.checkedAt {
                let description = model.distributionPointProblem == nil ? "Letzte Prüfung" : "Letzte erfolgreiche Prüfung"
                Text("\(description) · \(checked.formatted(.dateTime.day().month().hour().minute()))")
                    .font(.caption).foregroundStyle(.secondary)
                if report.points.isEmpty {
                    Text("Keine passenden Einträge gefunden. Prüfe die Zuordnung direkt in Jamf Pro.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(report.points) { point in
                        LabeledContent(point.name, value: "\(point.host) · ID \(point.id)")
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(point.name)
                            .accessibilityValue("\(point.host), ID \(point.id)")
                    }
                }
            } else {
                Text("Passende Einträge wurden noch nicht geprüft. Du kannst sie direkt in Jamf Pro nachsehen.")
                    .foregroundStyle(.secondary)
            }
            if let problem = model.distributionPointProblem {
                Label(problem.title, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.headline).foregroundStyle(.primary).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var feedback: some View {
        if working {
            ProgressView().controlSize(.small).accessibilityLabel("Download-Anmeldung wird aktualisiert")
        }
        if let message {
            Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
        }
    }

    private func run(_ action: DownloadAuthenticationAction, opening item: Sheet? = nil) {
        guard !working else { return }
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                if let value = try await model.changeDownloadAuthentication(action) { credential = value }
                if let item { sheet = item }
                if [.discardReplacement, .replaceImmediately, .finishRotation].contains(action) { sheet = nil }
            } catch DownloadAuthenticationReply.Problem.cancelled {
                // The system authorization dialog was dismissed.
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private enum Sheet: String, Identifiable {
        case setup, current, rotation

        var id: Self { self }
        var title: String {
            switch self {
            case .setup: "Download-Anmeldung einrichten"
            case .current: "Download-Zugangsdaten"
            case .rotation: "Download-Zugangsdaten rotieren"
            }
        }
    }

    private enum Confirmation {
        case require, disable, beginRotation, replaceImmediately, finishRotation

        var action: DownloadAuthenticationAction {
            switch self {
            case .require: .require
            case .disable: .disable
            case .beginRotation: .beginRotation
            case .replaceImmediately: .replaceImmediately
            case .finishRotation: .finishRotation
            }
        }

        var title: String {
            switch self {
            case .require: "Download-Anmeldung verlangen?"
            case .disable: "Download-Anmeldung ausschalten?"
            case .beginRotation: "Übergangsfrist starten?"
            case .replaceImmediately: "Zugangsdaten sofort ersetzen?"
            case .finishRotation: "Alte Zugangsdaten widerrufen?"
            }
        }

        var message: String {
            switch self {
            case .require: "Stelle sicher, dass die Jamf-Pro-Einträge dieses Caches das aktuelle Paar verwenden."
            case .disable: "Clients mit Netzwerkzugriff können Pakete ohne Anmeldung abrufen."
            case .beginRotation: "Beide Paare gelten eine Stunde lang. Danach wird das alte Paar automatisch ungültig, auch wenn noch kein Paketabruf mit dem neuen Paar bestätigt wurde."
            case .replaceImmediately: "Nur für einen sofortigen Widerruf. Das alte Paar wird ungültig, bevor ein Paketabruf mit dem neuen Paar geprüft wurde."
            case .finishRotation: "Ein vollständiger Abruf mit dem neuen Paar wurde bestätigt. Vergewissere dich, dass alle passenden Jamf-Einträge aktualisiert sind."
            }
        }

        var button: String {
            switch self {
            case .require: "Anmeldung verlangen"
            case .disable: "Ausschalten"
            case .beginRotation: "Übergangsfrist starten"
            case .replaceImmediately: "Sofort ersetzen"
            case .finishRotation: "Widerrufen"
            }
        }

        var destructive: Bool { self == .disable || self == .replaceImmediately || self == .finishRotation }
    }
}

private struct DownloadCredentialFields: View {
    let credential: DownloadCredential
    @State private var showsPassword = false
    @State private var copied = ""

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Text("Benutzername")
                Text(credential.username).font(.body.monospaced())
                Button("Kopieren") { copy(credential.username, label: "Benutzername kopiert") }
                    .accessibilityLabel("Benutzername kopieren")
            }
            GridRow {
                Text("Passwort")
                Text(showsPassword ? credential.password : "••••••••••••").font(.body.monospaced())
                    .accessibilityLabel(showsPassword ? credential.password : "Passwort verborgen")
                HStack {
                    Button(showsPassword ? "Verbergen" : "Anzeigen") { showsPassword.toggle() }
                        .accessibilityLabel(showsPassword ? "Passwort verbergen" : "Passwort anzeigen")
                    Button("Kopieren") { copy(credential.password, label: "Passwort kopiert") }
                        .accessibilityLabel("Passwort kopieren")
                }
            }
            if !copied.isEmpty {
                Text(copied).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func copy(_ value: String, label: String) {
        let item = NSPasteboardItem()
        item.setString(value, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.writeObjects([item]) { copied = label }
    }
}
