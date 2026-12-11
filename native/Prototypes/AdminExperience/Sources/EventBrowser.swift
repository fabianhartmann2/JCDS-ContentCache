import SwiftUI

struct EventBrowser: View {
    let events: [ObservedEvent]
    let debugMode: Bool
    @State private var level: EventLevel?
    @State private var kind: EventKind?
    @State private var query = ""
    @State private var selection: ObservedEvent.ID?
    @State private var displayedCount = 250

    private var filtered: [ObservedEvent] {
        events.filter { event in
            (level == nil || event.level == level) && (kind == nil || event.kind == kind)
                && event.matches(query, debugMode: debugMode)
        }
    }

    var body: some View {
        let matches = filtered
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 13) {
                Picker("Schweregrad", selection: $level) {
                    Text("Alle").tag(nil as EventLevel?)
                    Text("Warnungen").tag(EventLevel.warning as EventLevel?)
                    Text("Fehler").tag(EventLevel.error as EventLevel?)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Picker("Eventtyp", selection: $kind) {
                    Text("Alle Eventtypen").tag(nil as EventKind?)
                    ForEach(EventKind.allCases) { item in Text(item.rawValue).tag(item as EventKind?) }
                }.labelsHidden().fixedSize()
                Spacer()
            }
            if matches.isEmpty {
                ContentUnavailableView("Keine passenden Events", systemImage: "line.3.horizontal.decrease",
                                       description: Text("Ändere die Filter oder den Suchbegriff."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VSplitView {
                    VStack(alignment: .leading, spacing: 0) {
                        eventTable(Array(matches.prefix(displayedCount)))
                        if matches.count > displayedCount {
                            Button("Weitere Events laden") { displayedCount += 250 }
                                .padding(.top, 7)
                        }
                    }
                    .frame(minHeight: 170)
                    if let row = matches.first(where: { $0.id == selection }) {
                        EventDetails(event: row, debugMode: debugMode) { id in
                            level = nil
                            kind = nil
                            query = id
                            selection = id
                        }
                        .frame(minHeight: 194, idealHeight: 248)
                    } else {
                        Text("Wähle ein Event für die Details.")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Text("\(matches.count.formatted()) Events im gewählten Zeitraum")
                Spacer()
                if debugMode { Label("Debug-Modus aktiv", systemImage: "ladybug") }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .searchable(text: $query, placement: .toolbar, prompt: "Events suchen")
        .onChange(of: level) { displayedCount = 250 }
        .onChange(of: kind) { displayedCount = 250 }
        .onChange(of: query) { displayedCount = 250 }
        .onChange(of: debugMode) { if !debugMode { query = "" } }
    }

    private func eventTable(_ rows: [ObservedEvent]) -> some View {
        Table(rows, selection: $selection) {
            TableColumn("Zeitpunkt") { row in Text(row.time, format: .observabilityDateTime) }
                .width(min: 80, ideal: 98)
            TableColumn("Event") { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).lineLimit(1)
                    Text(row.filename ?? row.kind.rawValue).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }.width(min: 140, ideal: 182)
            TableColumn("Quelle") { row in Text(row.origin?.rawValue ?? "—") }.width(min: 43, ideal: 54)
            TableColumn("Status") { row in
                let label = Label(row.status.map(String.init) ?? row.level.rawValue, systemImage: row.level.symbol)
                    .accessibilityValue(row.level.rawValue)
                if selection == row.id { label }
                else { label.foregroundStyle(row.level.tint) }
            }.width(min: 55, ideal: 70)
        }
        .accessibilityLabel("Cache-Events")
    }
}

private struct EventDetails: View {
    let event: ObservedEvent
    let debugMode: Bool
    let follow: (String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Label(event.title, systemImage: event.level.symbol).font(.headline)
                    Spacer()
                    Text(event.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                }
                if let note = event.note {
                    Text(note).font(.callout).foregroundStyle(.secondary)
                }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    row("Event-ID", event.id)
                    if let file = event.filename { row("Paket", file) }
                    if let subnet = event.subnet { row("Quellnetz", subnet) }
                    if debugMode, event.kind == .request {
                        row("Client-IP", event.visibleClientIP(debugMode: debugMode) ?? "Nicht erfasst")
                    }
                    if let method = event.method, let status = event.status { row("HTTP", "\(method) · \(status)") }
                    if let client = event.clientKind { row("Clienttyp", client) }
                    if let bytes = event.bytes, let milliseconds = event.milliseconds {
                        row("Übertragung", "\(bytes.formatted()) Bytes · \(milliseconds.formatted()) ms")
                        row("Abschluss", event.incomplete ? "Unvollständig" : "Vollständig")
                    }
                    if let range = event.range { row("Range", range) }
                    if let contentRange = event.contentRange { row("Content-Range", contentRange) }
                    if let status = event.upstreamStatus {
                        row("Upstream", [String(status), event.upstreamMilliseconds.map { "\($0) ms" }].compactMap { $0 }.joined(separator: " · "))
                    }
                }
                .textSelection(.enabled)
                if let id = event.correlation {
                    Button("Verknüpftes Event anzeigen") { follow(id) }.buttonStyle(.link)
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityLabel("Eventdetails")
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
        .font(.callout)
    }
}

private extension EventLevel {
    var symbol: String {
        switch self {
        case .success: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        }
    }

    var tint: Color {
        switch self {
        case .success: .secondary
        case .warning: .orange
        case .error: .red
        }
    }
}
