import SwiftUI

struct SettingsView: View {
    let model: Preferences
    @State private var pane = PreferencePane.network

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $pane) {
                ForEach(PreferencePane.allCases) { tab in
                    Tab(tab.rawValue, systemImage: tab.symbol, value: tab) {
                        PreferenceForm(pane: tab, model: model)
                    }
                }
            }
            Divider()
            SettingsActions(model: model, pane: $pane)
        }
        .frame(minWidth: 640, idealWidth: 710, minHeight: 480, idealHeight: 640)
    }
}

private struct PreferenceForm: View {
    let pane: PreferencePane
    let model: Preferences

    var body: some View {
        let problems = model.problems
        Form {
            ForEach(pane.groups) { group in
                Section(group.title) {
                    ForEach(group.keys) { key in
                        PreferenceRow(key: key, model: model, problem: problems[key])
                    }
                }
            }
            if pane == .jamf {
                Section("Anmeldedaten") {
                    CredentialStatus(isManaged: model.profile == .valid)
                }
            }
            if pane == .tls {
                Section("Aktives Gateway") {
                    LabeledContent("TLS") { Label("TLS 1.3", systemImage: "lock.shield") }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct PreferenceRow: View {
    let key: PreferenceKey
    let model: Preferences
    let problem: String?

    var body: some View {
        let spec = key.spec
        let forced = model.profile?.values[key] != nil
        let pending = model.draft[key] != nil || model.resetKeys.contains(key)
        VStack(alignment: .leading, spacing: 5) {
            LabeledContent {
                if forced {
                    Text([displayText(model.displayed(key)), spec.unit].compactMap { $0 }.joined(separator: " "))
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                } else {
                    PreferenceInput(key: key, model: model)
                }
            } label: {
                Text(spec.title)
                PreferenceSource(
                    forced: forced, pending: pending,
                    isLocal: model.local[key] != nil, planned: spec.planned
                )
            }
            if let hint = spec.hint {
                Text(hint).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if pending || (model.notice == .invalidProfile && model.active[key] != model.displayed(key)) {
                LabeledContent("Aktiv") {
                    let value = model.active[key] ?? spec.initial
                    Text(value.isEmpty ? "Ohne Eintrag" : displayText(value))
                        .lineLimit(2)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: forced ? .combine : .contain)
        .contextMenu {
            if !forced, model.local[key] != nil || pending {
                Button("Standardwert verwenden") { model.useDefault(key) }
            }
        }
    }

    private func displayText(_ value: String) -> String {
        guard case .toggle = key.spec.control, let enabled = Bool(value) else { return value }
        return enabled ? "Ein" : "Aus"
    }
}

private struct PreferenceSource: View {
    let forced: Bool
    let pending: Bool
    let isLocal: Bool
    let planned: Bool

    var body: some View {
        HStack(spacing: 6) {
            if forced {
                Label("Von MDM erzwungen", systemImage: "lock.fill")
            } else if pending {
                Text("Ungespeicherte Änderung")
            } else {
                Text(isLocal ? "Lokal" : "Standard")
            }
            if planned {
                Text("·").accessibilityHidden(true)
                Text("Geplant")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

private struct PreferenceInput: View {
    let key: PreferenceKey
    let model: Preferences

    var body: some View {
        let spec = key.spec
        let value = Binding(get: { model.displayed(key) }, set: { model.set(key, to: $0) })
        switch spec.control {
        case .toggle:
            Toggle(spec.title, isOn: Binding(get: { value.wrappedValue == "true" },
                                             set: { value.wrappedValue = String($0) }))
                .toggleStyle(.switch)
                .labelsHidden()
        case .text:
            TextField(spec.title, text: value, axis: .vertical)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
                .frame(minWidth: 195, idealWidth: 300, maxWidth: 345)
        case .number, .gibibytes:
            HStack(spacing: 6) {
                TextField([spec.title, spec.unit].compactMap { $0 }.joined(separator: ", "), text: value)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 82)
                if let unit = spec.unit {
                    Text(unit)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
        case .list, .multiline:
            TextField(spec.title, text: value, axis: .vertical)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...4)
                .frame(minWidth: 168, idealWidth: 260, maxWidth: 330)
        case .choice(let options):
            Picker(spec.title, selection: value) {
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(maxWidth: 270)
        }
    }
}

private struct CredentialStatus: View {
    let isManaged: Bool
    @State private var showingHelp = false

    var body: some View {
        LabeledContent("Client-Secret") {
            if isManaged {
                Label("Von MDM erzwungen", systemImage: "lock.fill")
            } else {
                Label("Im Systemschlüsselbund", systemImage: "key.fill")
            }
            Button("Details …") { showingHelp = true }
        }
        .alert("Jamf-Anmeldedaten", isPresented: $showingHelp) {
            Button("OK", role: .cancel) {}
        } message: {
            if isManaged {
                Text("Das Konfigurationsprofil stellt das Client-Secret bereit. Die App zeigt nur seine Herkunft.")
            } else {
                Text("Der Dienst liest das Client-Secret aus dem Systemschlüsselbund. Diese Vorschau zeigt einen Beispielstatus.")
            }
        }
    }
}

private struct SettingsActions: View {
    let model: Preferences
    @Binding var pane: PreferencePane

    var body: some View {
        HStack(spacing: 12) {
            SettingsFeedback(model: model, pane: $pane)
            Spacer(minLength: 12)
            Button("Verwerfen", action: model.discard)
                .disabled(!model.hasChanges)
            Button("Übernehmen", action: model.apply)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canApply)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

private struct SettingsFeedback: View {
    let model: Preferences
    @Binding var pane: PreferencePane

    var body: some View {
        let problems = model.problems
        if let problemPane = PreferencePane.allCases.first(where: { tab in
            tab.groups.flatMap(\.keys).contains(where: { problems[$0] != nil })
        }) {
            Button {
                pane = problemPane
            } label: {
                Label {
                    Text(model.notice == .invalidProfile
                         ? "Profil ungültig · letzte gültige Werte aktiv"
                         : "Eingabe unter \(problemPane.rawValue) prüfen")
                } icon: {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            .buttonStyle(.plain)
        } else if model.hasChanges {
            Label("Ungespeicherte Änderungen", systemImage: "pencil")
                .foregroundStyle(.secondary)
        } else if model.notice == .applied {
            Label("Änderungen aktiv", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else if let profile = model.profile {
            Label(profile.rawValue, systemImage: "lock.shield")
                .foregroundStyle(.secondary)
        } else {
            Text("Demo-Einstellungen").foregroundStyle(.secondary)
        }
    }
}
