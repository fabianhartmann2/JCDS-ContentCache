import SwiftUI
import PlatformIPC

struct EventBrowser: View {
    let team: String
    let hours: Int?
    let debugMode: Bool
    @State private var level: EventLevel?
    @State private var kind: EventKind?
    @State private var query = ""
    @State private var selection: ObservedEvent.ID?
    @State private var events: [ObservedEvent] = []
    @State private var hasMore = false
    @State private var loadingID: UUID?
    @State private var generation = UUID()
    @State private var loaded = false
    @State private var latestSequence: Int64?
    @State private var olderCursor: ObservationQuery.Cursor?
    @State private var failed = false
    @State private var live = true

    private struct Filter: Equatable {
        let hours: Int?
        let level: EventLevel?
        let kind: EventKind?
        let search: String
        let debugMode: Bool
    }

    private var filter: Filter { Filter(hours: hours, level: level, kind: kind, search: query, debugMode: debugMode) }

    private var loading: Bool { loadingID != nil }
    private var hasFilters: Bool { level != nil || kind != nil || !query.isEmpty }

    @discardableResult
    @MainActor private func fetch(_ filter: Filter, cursor: ObservationQuery.Cursor? = nil,
                                  followingLive: Bool = false) async -> Bool {
        guard !loading, !followingLive || live else { return false }
        let requestID = UUID()
        let generation = generation
        let after = cursor == nil ? latestSequence : nil
        loadingID = requestID
        defer { if loadingID == requestID { loadingID = nil } }
        do {
            let request = ObservationQuery(hours: filter.hours, eventsOnly: true, level: filter.level,
                                           kind: filter.kind, search: filter.search, cursor: cursor,
                                           afterEventSequence: after)
            let reply = try await StatusClient.readObservations(request, team: team)
            guard self.filter == filter, self.generation == generation, !Task.isCancelled,
                  !followingLive || live else { return false }
            if let start = reply.eventWindowStart { events.removeAll { $0.time < start } }
            if cursor != nil {
                merge(reply.events)
                if let last = reply.events.last { olderCursor = .init(last) }
                hasMore = reply.hasMore
            } else if after == nil {
                events = reply.events
                olderCursor = events.last.map(ObservationQuery.Cursor.init)
                hasMore = reply.hasMore
                latestSequence = reply.eventSequence
            } else {
                let limit = max(1_000, events.count)
                let incoming = reply.events.filter { event in
                    guard hasMore, let olderCursor else { return true }
                    return (event.time, event.id) > (olderCursor.time, olderCursor.id)
                }
                merge(incoming)
                if events.count > limit {
                    events.removeLast(events.count - limit)
                    olderCursor = events.last.map(ObservationQuery.Cursor.init)
                    hasMore = true
                } else if !hasMore {
                    olderCursor = events.last.map(ObservationQuery.Cursor.init)
                }
                latestSequence = reply.eventSequence
            }
            loaded = true
            failed = false
            return after != nil && reply.hasMore
        } catch {
            guard self.filter == filter, self.generation == generation, !Task.isCancelled,
                  !followingLive || live else { return false }
            failed = true
            return false
        }
    }

    private func merge(_ incoming: [ObservedEvent]) {
        guard !incoming.isEmpty else { return }
        var byID = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
        for event in incoming { byID[event.id] = event }
        events = byID.values.sorted { ($0.time, $0.id) > ($1.time, $1.id) }
    }

    var body: some View {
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
                if hasFilters {
                    Button("Filter zurücksetzen") {
                        level = nil
                        kind = nil
                        query = ""
                    }
                    .labelStyle(.titleOnly)
                }
                Spacer(minLength: 0)
                Button {
                    live.toggle()
                } label: {
                    Label(live ? "Live" : "Pausiert", systemImage: live ? "dot.radiowaves.left.and.right" : "pause.circle")
                        .foregroundStyle(live && !failed ? Color.accentColor : .secondary)
                }
                .help(live ? "Live-Aktualisierung pausieren" : "Live-Aktualisierung fortsetzen")
                .accessibilityHint(live ? "Pausiert die automatische Aktualisierung" : "Setzt die automatische Aktualisierung fort")
                Button { Task { await fetch(filter) } } label: {
                    Label("Events neu laden", systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly)
                .disabled(loading)
            }
            if loading && !loaded {
                ProgressView("Events werden geladen").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if failed && events.isEmpty {
                ContentUnavailableView("Events nicht verfügbar", systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if events.isEmpty {
                ContentUnavailableView(hasFilters ? "Keine passenden Events" : "Noch keine Events",
                                       systemImage: "line.3.horizontal.decrease",
                                       description: hasFilters ? Text("Ändere die Filter oder den Suchbegriff.")
                                           : Text("Im gewählten Zeitraum wurden keine Events erfasst."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VSplitView {
                    VStack(alignment: .leading, spacing: 0) {
                        eventTable(events)
                        if hasMore, let olderCursor {
                            Button("Weitere Events laden") {
                                live = false
                                Task { await fetch(filter, cursor: olderCursor) }
                            }
                                .disabled(loading)
                                .padding(.top, 7)
                        }
                    }
                    .frame(minHeight: 170)
                    if let row = events.first(where: { $0.id == selection }) {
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
                Text(events.count == 1 ? "1 Event geladen" : "\(events.count.formatted()) Events geladen")
                Spacer()
                if live && failed && !events.isEmpty {
                    Label("Live-Aktualisierung unterbrochen", systemImage: "exclamationmark.triangle")
                }
                if debugMode { Label("Debug-Modus aktiv", systemImage: "ladybug") }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .searchable(text: $query, placement: .toolbar, prompt: "Events suchen")
        .task(id: filter) {
            let current = filter
            generation = UUID()
            loadingID = nil
            events = []
            hasMore = false
            failed = false
            loaded = false
            latestSequence = nil
            olderCursor = nil
            if current.search.isEmpty || selection != current.search { selection = nil }
            if !current.search.isEmpty {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            var backlog = await fetch(current)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: backlog && live ? .milliseconds(150) : .seconds(2))
                } catch { return }
                backlog = live ? await fetch(current, followingLive: true) : false
            }
        }
        .onChange(of: selection) { _, value in
            if value != nil { live = false }
        }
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
        .onScrollGeometryChange(for: Bool.self, of: { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 4
        }, action: { _, awayFromTop in
            if awayFromTop { live = false }
        })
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
                    Text(event.downloadAuthenticationEvent == true ? "Anmeldung" : event.kind.rawValue)
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let note = event.note {
                    Text(note).font(.callout).foregroundStyle(.secondary)
                }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    row("Event-ID", event.id)
                    if let file = event.filename { row("Paket", file) }
                    if let subnet = event.subnet { row("Quellnetz", subnet) }
                    if debugMode, event.kind == .request || event.downloadAuthenticationEvent == true && event.clientIP != nil {
                        row("Client-IP", event.visibleClientIP(debugMode: debugMode) ?? "Nicht erfasst")
                    }
                    if let status = event.status {
                        row("HTTP", event.method.map { "\($0) · \(status)" } ?? String(status))
                    }
                    if let count = event.occurrences { row("Anfragen", count.formatted()) }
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
