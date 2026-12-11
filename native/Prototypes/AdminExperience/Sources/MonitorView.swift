import Charts
import SwiftUI

private enum Destination: String, CaseIterable, Identifiable {
    case overview = "Übersicht"
    case measurements = "Messwerte"
    case events = "Events"
    case services = "Dienste"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.50percent"
        case .measurements: "chart.xyaxis.line"
        case .events: "list.bullet.rectangle"
        case .services: "server.rack"
        }
    }
}

struct MonitorView: View {
    let preferences: Preferences
    @Binding var feedState: FeedState
    @State private var destination: Destination? = CommandLine.arguments.contains("--package-review") ? .measurements : .overview
    @State private var range = ObservationRange.day

    var body: some View {
        NavigationSplitView {
            List(selection: $destination) {
                Section("JCDS Cache") {
                    ForEach(Destination.allCases) { item in
                        Label(item.rawValue, systemImage: item.symbol).tag(item)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 155, ideal: 195, max: 245)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                SettingsLink {
                    Label("Einstellungen", systemImage: "gearshape")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 17)
                .padding(.vertical, 13)
            }
        } detail: {
            MonitorDetail(
                destination: destination ?? .overview,
                range: range, feedState: feedState, preferences: preferences
            )
            .navigationTitle((destination ?? .overview).rawValue)
            .toolbar {
                if destination != .services {
                    ToolbarItem(placement: .primaryAction) {
                        Picker("Zeitraum", selection: $range) {
                            ForEach(ObservationRange.allCases) { span in Text(span.rawValue).tag(span) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .help("Zeitraum der Diagramme und der Stichproben")
                    }
                }
            }
        }
    }

    private var rangePicker: some View {
        Picker("Zeitraum", selection: $range) {
            ForEach(ObservationRange.allCases) { span in Text(span.rawValue).tag(span) }
        }
        .help("Zeitraum der Messwerte und Events")
    }
}

private struct MonitorDetail: View {
    let destination: Destination
    let range: ObservationRange
    let feedState: FeedState
    let preferences: Preferences

    var body: some View {
        switch destination {
        case .services:
            ServiceDetails(state: feedState, activePort: preferences.active[.listenPort] ?? "8443",
                           activeLimit: preferences.active[.maxConcurrentFills] ?? "8",
                           profile: preferences.profile, invalidProfile: preferences.notice == .invalidProfile)
        case .overview, .measurements, .events:
            if feedState == .loading {
                ProgressView("Messwerte werden geladen …")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if feedState == .empty {
                ContentUnavailableView("Noch keine Messwerte", systemImage: "chart.xyaxis.line", description: Text("Sobald ein Messwert oder Event vorliegt, erscheint hier der Verlauf."))
            } else {
                let retention = Int(preferences.active[.metricsRetentionDays] ?? "") ?? 30
                let snapshot = ObservationFeed.standard.snapshot(range: range, retention: retention)
                switch destination {
                case .overview:
                    ObservabilityOverview(snapshot: snapshot, state: feedState,
                                          activity: .preview(interval: snapshot.interval, range: range))
                case .measurements: ObservationMeasurements(snapshot: snapshot, range: range, state: feedState)
                case .events: EventBrowser(events: snapshot.events, debugMode: preferences.metricsDebugEnabled)
                case .services: EmptyView()
                }
            }
        }
    }
}

struct MonitorHeading: View {
    let title: String
    let state: FeedState
    let updated: Date?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                identity
                Spacer(minLength: 12)
                info
            }
            VStack(alignment: .leading, spacing: 8) {
                identity
                info
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.largeTitle.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text("cache-zrh.example.invalid")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(state.rawValue)
            } icon: {
                Image(systemName: state == .live ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(state == .live ? Color.green : Color.orange)
            }
            if let updated {
                Text("Demo · Stand \(updated, format: .monitorTime)")
                    .foregroundStyle(.secondary)
            } else {
                Text("Demo").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }
}

struct StaleDataNotice: View {
    var body: some View {
        Label("Der Verlauf zeigt die zuletzt empfangenen Messwerte.", systemImage: "clock.badge.exclamationmark")
            .foregroundStyle(.secondary)
            .font(.callout)
    }
}

struct SummaryValue: View {
    let title: String
    let value: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            Text(value).font(.title.weight(.semibold)).monospacedDigit()
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private enum MeasureKind: String, CaseIterable, Identifiable {
    case load = "Auslastung"
    case transfers = "Ergebnisse"
    case storage = "Speicher"
    case counters = "Zähler"

    var id: Self { self }

    var title: String {
        switch self {
        case .load: "Fills und Warteschlange"
        case .transfers: "Abgeschlossene und fehlgeschlagene Fills"
        case .storage: "Freier Cache-Speicher"
        case .counters: "Zähler seit Helper-Start"
        }
    }

    func note(for range: TimeRange) -> String {
        switch self {
        case .load: "Anfragen zum Zeitpunkt der Stichprobe"
        case .transfers: "Anzahl je \(range.resultMinutes)-Minuten-Intervall"
        case .storage: "Verfügbarer Speicher in GiB"
        case .counters: "Kumulierte Werte der laufenden Beispielsitzung"
        }
    }
}

struct FillMeasurementsContent: View {
    let range: TimeRange
    @State private var kind = MeasureKind.load

    var body: some View {
        let samples = DemoFeed.standard.samples(in: range)
        Picker("Fill-Messwert", selection: $kind) {
            ForEach(MeasureKind.allCases) { group in Text(group.rawValue).tag(group) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        if kind == .counters, let latest = samples.last {
            CounterTable(sample: latest)
        } else {
            ChartPanel(kind: kind, samples: samples, range: range)
        }
    }
}

private struct ChartPanel: View {
    let kind: MeasureKind
    let samples: [Sample]
    let range: TimeRange
    @State private var selectedDate: Date?
    @State private var showsTable = false

    var body: some View {
        let readings = kind == .transfers ? DemoFeed.resultIntervals(in: samples, range: range) : samples
        let selection = selectedDate.flatMap { date in
            readings.min { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }
        }
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top) {
                    ChartHeading(kind: kind, range: range)
                    Spacer(minLength: 12)
                    displayPicker
                }
                VStack(alignment: .leading, spacing: 8) {
                    ChartHeading(kind: kind, range: range)
                    displayPicker
                }
            }

            if showsTable {
                SamplesTable(samples: readings.reversed(), kind: kind)
                    .frame(height: 252)
            } else {
                MetricPlot(kind: kind, samples: readings, range: range, date: $selectedDate, selected: selection)
                    .frame(height: 218)
                    .accessibilityLabel(kind.title)
                    .accessibilityHint("Die Ansicht Tabelle enthält alle Messpunkte.")
                PlotLegend(kind: kind)
                SampleReadout(kind: kind, sample: selection ?? readings.last, isSelected: selection != nil)
            }
        }
        .onChange(of: kind) { selectedDate = nil }
        .onChange(of: range) { selectedDate = nil }
    }

    private var displayPicker: some View {
        Picker("Darstellung", selection: $showsTable) {
            Text("Diagramm").tag(false)
            Text("Tabelle").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

private struct ChartHeading: View {
    let kind: MeasureKind
    var range = TimeRange.sixHours

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(kind.title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(kind.note(for: range))
                .foregroundStyle(.secondary)
                .font(.callout)
        }
    }
}

private struct MetricPlot: View {
    let kind: MeasureKind
    let samples: [Sample]
    let range: TimeRange
    @Binding var date: Date?
    let selected: Sample?

    var body: some View {
        Chart {
            ForEach(samples) { sample in
                marks(for: sample)
            }
            if kind == .load {
                RuleMark(y: .value("Fill-Limit", DemoFeed.fillLimit))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))
            }
            if kind == .storage {
                RuleMark(y: .value("Mindestreserve", DemoFeed.minimumFreeGiB))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))
            }
            if let selected {
                RuleMark(x: .value("Auswahl", selected.time))
                    .foregroundStyle(.primary.opacity(0.44))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .accessibilityHidden(true)
            }
        }
        .chartXScale(range: .plotDimension(startPadding: 10, endPadding: 27))
        .chartXAxis {
            if range == .hour {
                AxisMarks(values: .stride(by: .minute, count: 15)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .monitorTime, anchor: .top)
                }
            } else {
                AxisMarks(values: .stride(by: .hour, count: range.axisHours)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .monitorTime, anchor: .top)
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { _ in
                AxisGridLine()
                AxisValueLabel()
            }
        }
        .chartForegroundStyleScale([
            "Aktive Fills": Color.blue, "Wartend": Color.orange,
            "Abgeschlossen": Color.blue, "Fehlgeschlagen": Color.orange
        ])
        .chartLegend(.hidden)
        .chartXSelection(value: $date)
    }

    @ChartContentBuilder
    private func marks(for sample: Sample) -> some ChartContent {
        switch kind {
        case .load:
            LineMark(x: .value("Zeit", sample.time), y: .value("Anfragen", sample.active), series: .value("Reihe", "Aktive Fills"))
                .foregroundStyle(Color.blue)
                .lineStyle(StrokeStyle(lineWidth: 2.3))
                .accessibilityLabel("Aktive Fills")
                .accessibilityValue("\(sample.active)")
            LineMark(x: .value("Zeit", sample.time), y: .value("Anfragen", sample.queued), series: .value("Reihe", "Wartend"))
                .foregroundStyle(Color.orange)
                .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 3]))
                .accessibilityLabel("Wartende Anfragen")
                .accessibilityValue("\(sample.queued)")
        case .transfers:
            let halfWidth = Double(range.resultMinutes) * 20
            RectangleMark(
                xStart: .value("Beginn des Balkens", sample.time.addingTimeInterval(-halfWidth)),
                xEnd: .value("Ende des Balkens", sample.time.addingTimeInterval(halfWidth)),
                yStart: .value("Fills", 0),
                yEnd: .value("Fills", sample.completed)
            )
            .foregroundStyle(by: .value("Ergebnis", "Abgeschlossen"))
            .accessibilityLabel("Abgeschlossene Fills")
            .accessibilityValue("\(sample.completed)")
            if sample.failed > 0 {
                PointMark(x: .value("Zeit", sample.time), y: .value("Fills", sample.failed))
                    .foregroundStyle(by: .value("Ergebnis", "Fehlgeschlagen"))
                    .symbol(.diamond)
                    .accessibilityLabel("Fehlgeschlagene Fills")
            }
        case .storage:
            LineMark(x: .value("Zeit", sample.time), y: .value("GiB", sample.availableGiB))
                .foregroundStyle(Color.blue)
                .lineStyle(StrokeStyle(lineWidth: 2.3))
                .accessibilityLabel("Freier Cache-Speicher in GiB")
        case .counters:
            RuleMark(y: .value("Anfragen", 0)).accessibilityHidden(true)
        }
    }
}

private struct PlotLegend: View {
    let kind: MeasureKind

    var body: some View {
        HStack(spacing: 16) {
            switch kind {
            case .load:
                LegendKey(title: "Aktive Fills", icon: "minus", color: .blue)
                LegendKey(title: "Wartend", icon: "ellipsis", color: .orange)
                LegendKey(title: "Fill-Limit bei Messung", icon: "line.horizontal.3", color: .secondary)
            case .transfers:
                LegendKey(title: "Abgeschlossen", icon: "rectangle.portrait.fill", color: .blue)
                LegendKey(title: "Fehlgeschlagen", icon: "diamond.fill", color: .orange)
            case .storage:
                LegendKey(title: "Freier Speicher", icon: "minus", color: .blue)
                LegendKey(title: "Mindestreserve bei Messung", icon: "ellipsis", color: .secondary)
            case .counters:
                EmptyView()
            }
        }
        .font(.caption)
    }
}

private struct LegendKey: View {
    let title: String
    let icon: String
    let color: Color

    var body: some View {
        Label {
            Text(title).foregroundStyle(.secondary)
        } icon: {
            Image(systemName: icon).foregroundStyle(color)
        }
    }
}

private struct SampleReadout: View {
    let kind: MeasureKind
    let sample: Sample?
    let isSelected: Bool

    var body: some View {
        if let sample {
            LabeledContent {
                switch kind {
                case .load:
                    Text("\(sample.active) aktiv · \(sample.queued) wartend")
                case .transfers:
                    Text("\(sample.completed) abgeschlossen · \(sample.failed) fehlgeschlagen")
                case .storage:
                    Text("\(sample.availableGiB, format: .number.precision(.fractionLength(1))) GiB frei")
                case .counters:
                    EmptyView()
                }
            } label: {
                if isSelected {
                    Text("Auswahl · \(sample.time, format: .dateTime.day().month()) · \(sample.time, format: .monitorTime)")
                } else if kind == .transfers {
                    Text("Letztes Intervall bis \(sample.time, format: .monitorTime)")
                } else {
                    Text("Letzte Stichprobe · \(sample.time, format: .monitorTime)")
                }
            }
            .font(.callout)
            .monospacedDigit()
            .padding(.top, 4)
        }
    }
}

private struct SamplesTable: View {
    let samples: [Sample]
    let kind: MeasureKind

    var body: some View {
        Table(samples) {
            TableColumn("Datum und Uhrzeit") { sample in
                Text("\(sample.time, format: .dateTime.day().month()) · \(sample.time, format: .monitorTime)")
            }
            .width(min: 110, ideal: 150)

            if kind == .load {
                TableColumn("Aktive Fills") { sample in Text(sample.active.formatted()).monospacedDigit() }
                TableColumn("Wartend") { sample in Text(sample.queued.formatted()).monospacedDigit() }
            }
            if kind == .transfers {
                TableColumn("Abgeschlossen") { sample in Text(sample.completed.formatted()).monospacedDigit() }
                TableColumn("Fehlgeschlagen") { sample in Text(sample.failed.formatted()).monospacedDigit() }
            }
            if kind == .storage {
                TableColumn("Freier Speicher (GiB)") { sample in
                    Text(sample.availableGiB, format: .number.precision(.fractionLength(1))).monospacedDigit()
                }
            }
        }
        .accessibilityLabel(kind.title)
    }
}

private struct CounterTable: View {
    let sample: Sample

    var body: some View {
        let totals = sample.totals
        VStack(alignment: .leading, spacing: 12) {
            ChartHeading(kind: .counters)
            let rows = [
                CounterRow("Abgeschlossene Fills", totals.completed),
                CounterRow("Fehlgeschlagene Fills", totals.failed),
                CounterRow("Spitzenwert der Warteschlange", totals.peak),
                CounterRow("In die Warteschlange aufgenommen", totals.admissions),
                CounterRow("Wartezeit überschritten", totals.timeouts),
                CounterRow("Warteschlangenlimit erreicht", totals.queueRejections),
                CounterRow("Wartezeit gesamt", "\((Double(totals.waitMilliseconds) / 1000).formatted(.number.precision(.fractionLength(1)))) s"),
                CounterRow("Wartezeit im Mittel", totals.meanWait.map { "\($0.formatted(.number.precision(.fractionLength(2)))) s" } ?? "—"),
                CounterRow("Wegen Speicherreserve abgelehnt", totals.storageRejections)
            ]
            Table(rows) {
                TableColumn("Messwert", value: \.title).width(min: 235, ideal: 420)
                TableColumn("Wert") { row in Text(row.value).monospacedDigit() }.width(min: 70, ideal: 100)
            }
            .frame(height: 286)
            .accessibilityLabel("Zähler seit dem Helper-Start")
        }
    }
}

private struct CounterRow: Identifiable {
    let title: String
    let value: String
    var id: String { title }

    init(_ title: String, _ value: String) {
        self.title = title
        self.value = value
    }

    init(_ title: String, _ value: Int) {
        self.init(title, value.formatted())
    }
}

private struct ServiceDetails: View {
    let state: FeedState
    let activePort: String
    let activeLimit: String
    let profile: DemoProfile?
    let invalidProfile: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                MonitorHeading(title: "Cache-Dienste", state: state, updated: nil)
                Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 14) {
                    GridRow {
                        Text("Dienst").font(.headline)
                        Text("Status").font(.headline)
                    }
                    Divider()
                    GridRow {
                        Label("Gateway", systemImage: "network")
                        if state == .live { Text("TLS 1.3 · Port \(activePort)") }
                        else { Text("Status unbekannt").foregroundStyle(.secondary) }
                    }
                    GridRow {
                        Label("Cache-Helper", systemImage: "server.rack")
                        if state == .live { Text("Erreichbar · UID 0") }
                        else { Text(state == .offline ? "Nicht erreichbar" : "Warte auf Status").foregroundStyle(.secondary) }
                    }
                    GridRow {
                        Label("Einstellungen", systemImage: "gearshape")
                        Text(profile?.rawValue ?? "Lokale Konfiguration")
                    }
                    GridRow {
                        Label("Aktives Fill-Limit", systemImage: "gauge.with.dots.needle.50percent")
                        Text(activeLimit).monospacedDigit()
                    }
                }
                if invalidProfile {
                    Label("Das Profil enthält einen ungültigen Wert. Die letzte gültige Konfiguration ist aktiv.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                SettingsLink()
            }
            .padding(26)
            .frame(maxWidth: 1050, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}
