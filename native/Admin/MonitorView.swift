import Charts
import PlatformIPC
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
    let model: LiveMeasurements
    @State private var destination: Destination? = .overview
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
            .safeAreaInset(edge: .bottom) {
                SettingsLink {
                    Label("Einstellungen", systemImage: "gearshape")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .padding(14)
            }
        } detail: {
            MonitorDetail(destination: destination ?? .overview, model: model, range: range)
                .navigationTitle((destination ?? .overview).rawValue)
                .toolbar {
                    if destination != .services {
                        ToolbarItem(placement: .primaryAction) {
                            if destination == .events {
                                rangePicker.pickerStyle(.menu).labelsHidden().fixedSize()
                            } else {
                                rangePicker.pickerStyle(.segmented).labelsHidden().fixedSize()
                            }
                        }
                    }
                }
        }
    }

    private var rangePicker: some View {
        Picker("Zeitraum", selection: $range) {
            ForEach(ObservationRange.allCases) { span in Text(span.rawValue).tag(span) }
        }.help("Zeitraum der Messwerte und Events")
    }
}

private struct MonitorDetail: View {
    let destination: Destination
    let model: LiveMeasurements
    let range: ObservationRange

    var body: some View {
        if destination == .services {
            ServicesView(model: model)
        } else if let issue = model.cacheFolderIssue, destination != .events {
            ContentUnavailableView {
                Label("Cache-Ordner blockiert den Start", systemImage: "folder.badge.gearshape")
            } description: {
                Text(issue.explanation)
            } actions: {
                CacheFolderRepairControls(model: model, issue: issue)
            }
        } else if destination == .events {
            EventBrowser(team: model.team, hours: range.hours, debugMode: model.debugEnabled)
        } else if model.latest != nil || model.observations != nil || model.gateway?.gatewayAvailability != nil {
            dashboard
                .task(id: range) { await model.pollObservations(range) }
        } else {
            MonitorPlaceholder(state: model.state)
        }
    }

    @ViewBuilder private var dashboard: some View {
        if let snapshot = model.observations {
            switch destination {
            case .overview:
                ObservabilityOverview(snapshot: snapshot, state: model.state,
                                      activeClientDownloads: model.gateway?.cache?.traffic?.activeDownloads,
                                      activeJCDSDownloads: model.gateway?.cache?.helper?.activeDownloads)
            case .measurements:
                if let sample = model.latest {
                    ObservationMeasurements(snapshot: snapshot, model: model, latest: sample, range: range)
                } else {
                    MonitorPlaceholder(state: model.state)
                }
            default: EmptyView()
            }
        } else if model.observationsUnavailable {
            ContentUnavailableView("Messwertverlauf nicht verfügbar", systemImage: "chart.xyaxis.line")
        } else {
            ProgressView("Messwertverlauf wird geladen")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct StaleDataNotice: View {
    var body: some View {
        Label("Der Verlauf zeigt die zuletzt empfangenen Messwerte.", systemImage: "clock.badge.exclamationmark")
            .foregroundStyle(.secondary).font(.callout)
    }
}

private struct MonitorPlaceholder: View {
    let state: FeedState

    var body: some View {
        switch state {
        case .loading, .applyingSettings:
            ProgressView(state.title)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unconfigured, .activationFailed:
            ContentUnavailableView {
                Label(state.title, systemImage: "gearshape")
            } description: {
                if state == .unconfigured {
                    Text("Hinterlege die Jamf-Konfiguration und das Client-Secret. Das Gateway bereitet seine TLS-Identität automatisch vor.")
                } else {
                    Text("In den Einstellungen findest du den Status der Aktivierung und der Konfigurationsprofile.")
                }
            } actions: {
                SettingsLink { Text("Einstellungen öffnen") }
            }
        default:
            ContentUnavailableView(
                state.title, systemImage: "chart.xyaxis.line",
                description: Text("Unter «Dienste» kannst du Gateway und Helper prüfen.")
            )
        }
    }
}

struct MonitorHeading: View {
    let title: String
    let state: FeedState
    let updated: Date

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text(state.title)
                } icon: {
                    Image(systemName: state == .live ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(state == .live ? Color.green : Color.orange)
                }
                Text("Stand \(updated, format: .monitorTime)").foregroundStyle(.secondary)
            }
            .font(.callout)
        }
    }
}

private struct SnapshotSummary: View {
    let sample: MetricSample

    var body: some View {
        HStack(spacing: 0) {
            SummaryValue(title: "Aktive Fills", value: active, detail: "Gleichzeitige Downloads")
            Divider().padding(.horizontal, 16)
            SummaryValue(title: "Wartend", value: sample.fill.map { $0.queued.formatted() } ?? "—", detail: "Anfragen in der Queue")
            Divider().padding(.horizontal, 16)
            SummaryValue(title: "Freier Speicher", value: displayGiB(sample.availableGiB),
                         detail: "Mindestreserve \(displayGiB(MetricSample.gibibytes(sample.minimumFreeBytes)))")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var active: String {
        guard let fill = sample.fill else { return "—" }
        if let limit = fill.maxConcurrentFills { return "\(fill.active) / \(limit)" }
        return fill.active.formatted()
    }
}

private struct RequestSummary: View {
    let counters: TrafficCounters

    var body: some View {
        HStack(spacing: 0) {
            SummaryValue(title: "Paketabrufe", value: counters.requests.formatted(), detail: "Seit Gateway-Start")
            Divider().padding(.horizontal, 16)
            SummaryValue(title: "Cache-Treffer", value: counters.localHits.formatted(),
                         detail: counters.hitRatio.formatted(.percent.precision(.fractionLength(0))))
            Divider().padding(.horizontal, 16)
            SummaryValue(title: "Fehlgeschlagen", value: counters.failures.formatted(), detail: "Paketabrufe")
        }
        .fixedSize(horizontal: false, vertical: true)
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

private enum MetricKind: String, CaseIterable, Identifiable {
    case load = "Auslastung"
    case results = "Paketabrufe"
    case storage = "Speicher"
    case counters = "Zähler"

    var id: Self { self }
    var title: String {
        switch self {
        case .load: "Fills und Warteschlange"
        case .results: "Paketabrufe und Cache-Treffer"
        case .storage: "Freier Cache-Speicher"
        case .counters: "Zähler seit Helper-Start"
        }
    }
}

struct MeasurementsPanel: View {
    let model: LiveMeasurements
    let sample: MetricSample
    let range: TimeRange
    @State private var kind = MetricKind.load

    var body: some View {
        Picker("Messwertgruppe", selection: $kind) {
            ForEach(MetricKind.allCases.filter { $0 != .results }) { item in Text(item.rawValue).tag(item) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()

        if kind == .counters {
            CounterTable(fill: sample.fill)
        } else {
            if kind == .results, let traffic = model.traffic { RequestSummary(counters: traffic.totals) }
            HistoryPanel(kind: kind, samples: model.samples(in: range),
                         results: kind == .results ? model.results(in: range) : [], range: range,
                         trafficObservedAt: model.traffic?.observedAt)
        }
    }
}

private struct HistoryPanel: View {
    let kind: MetricKind
    let samples: [MetricSample]
    let results: [ResultInterval]
    let range: TimeRange
    var trafficObservedAt: Date? = nil
    @State private var selected: Date?
    @State private var showsTable = false

    private var points: [MetricSample] {
        switch kind {
        case .load: samples.filter { $0.fill != nil }
        case .storage: samples.filter { $0.availableGiB != nil }
        case .results, .counters: []
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    title
                    Spacer(minLength: 10)
                    displayPicker
                }
                VStack(alignment: .leading) {
                    title
                    displayPicker
                }
            }
            if kind == .results && results.isEmpty {
                ContentUnavailableView("Noch kein Verlauf", systemImage: "chart.bar",
                                       description: Text("Hier erscheinen Paketanfragen, sobald der Gateway sie erfasst hat."))
            } else if kind != .results && points.isEmpty {
                ContentUnavailableView("Messwert nicht verfügbar", systemImage: "chart.xyaxis.line")
            } else if showsTable {
                MetricTable(kind: kind, samples: points.reversed(), results: results.reversed())
                    .frame(height: 252)
            } else {
                MetricPlot(kind: kind, points: points, results: results, range: range,
                           endTime: kind == .results ? trafficObservedAt ?? .now : points.last?.time ?? .now,
                           selected: $selected)
                    .frame(height: 218)
                    .accessibilityLabel(kind.title)
                    .accessibilityHint("In der Tabellenansicht sind die Stichproben als Zeilen verfügbar.")
                PlotLegend(kind: kind)
                PlotReadout(kind: kind, points: points, results: results, selection: selected)
            }
        }
        .onChange(of: kind) { selected = nil }
        .onChange(of: range) { selected = nil }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(kind.title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if kind == .results {
                Text("Intervalle von bis zu \(range.intervalMinutes) Min.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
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

private struct MetricPlot: View {
    let kind: MetricKind
    let points: [MetricSample]
    let results: [ResultInterval]
    let range: TimeRange
    let endTime: Date
    @Binding var selected: Date?

    var body: some View {
        Chart {
            ForEach(points) { point in pointMarks(point) }
            ForEach(results) { interval in
                let midpoint = interval.start.addingTimeInterval(interval.end.timeIntervalSince(interval.start) / 2)
                BarMark(x: .value("Intervall", midpoint), y: .value("Abrufe", interval.requests), width: .fixed(12))
                    .foregroundStyle(Color.blue)
                    .accessibilityLabel("Paketabrufe")
                PointMark(x: .value("Intervall", midpoint), y: .value("Abrufe", interval.localHits))
                    .symbol(.diamond)
                    .foregroundStyle(Color.orange)
                    .accessibilityLabel("Cache-Treffer")
            }
            if let selected {
                RuleMark(x: .value("Auswahl", selected))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .chartXSelection(value: $selected)
        .chartXScale(domain: endTime.addingTimeInterval(-Double(range.hours * 3_600))...endTime,
                     range: .plotDimension(startPadding: 14, endPadding: 32))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                AxisGridLine()
                if range.hours > 24 {
                    AxisValueLabel(format: .dateTime.day().month(.abbreviated), anchor: .top)
                } else {
                    AxisValueLabel(format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(), anchor: .top)
                }
            }
        }
        .chartYAxis { AxisMarks(position: .leading) }
    }

    @ChartContentBuilder
    private func pointMarks(_ point: MetricSample) -> some ChartContent {
        if kind == .load, let fill = point.fill {
            LineMark(x: .value("Zeit", point.time), y: .value("Anfragen", fill.active),
                     series: .value("Reihe", "Aktiv \(point.segment)"))
                .foregroundStyle(Color.blue).accessibilityLabel("Aktive Fills")
            PointMark(x: .value("Zeit", point.time), y: .value("Anfragen", fill.active))
                .symbolSize(8).foregroundStyle(Color.blue).accessibilityHidden(true)
            LineMark(x: .value("Zeit", point.time), y: .value("Anfragen", fill.queued),
                     series: .value("Reihe", "Wartend \(point.segment)"))
                .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 3]))
                .foregroundStyle(Color.orange).accessibilityLabel("Wartend")
            if let limit = fill.maxConcurrentFills {
                LineMark(x: .value("Zeit", point.time), y: .value("Anfragen", limit),
                         series: .value("Reihe", "Fill-Limit \(point.segment)"))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))
                    .foregroundStyle(.secondary).accessibilityLabel("Fill-Limit")
            }
        } else if kind == .storage, let free = point.availableGiB {
            LineMark(x: .value("Zeit", point.time), y: .value("GiB", free),
                     series: .value("Reihe", "Speicher \(point.segment)"))
                .foregroundStyle(Color.blue).accessibilityLabel("Freier Speicher in GiB")
            PointMark(x: .value("Zeit", point.time), y: .value("GiB", free))
                .symbolSize(8).foregroundStyle(Color.blue).accessibilityHidden(true)
            LineMark(x: .value("Zeit", point.time), y: .value("GiB", MetricSample.gibibytes(point.minimumFreeBytes)),
                     series: .value("Reihe", "Mindestreserve \(point.segment)"))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))
                .foregroundStyle(.secondary).accessibilityLabel("Mindestreserve")
        }
    }
}

private struct PlotLegend: View {
    let kind: MetricKind

    var body: some View {
        HStack(spacing: 14) {
            switch kind {
            case .load:
                Label("Aktive Fills", systemImage: "minus")
                Label("Wartend", systemImage: "ellipsis")
                Label("Fill-Limit bei Messung", systemImage: "line.horizontal.3")
            case .results:
                Label("Paketabrufe", systemImage: "rectangle.portrait.fill")
                Label("Cache-Treffer", systemImage: "diamond.fill")
            case .storage:
                Label("Freier Speicher", systemImage: "minus")
                Label("Mindestreserve bei Messung", systemImage: "ellipsis")
            case .counters:
                EmptyView()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

private struct PlotReadout: View {
    let kind: MetricKind
    let points: [MetricSample]
    let results: [ResultInterval]
    let selection: Date?

    var body: some View {
        if kind == .results, let item = results.min(by: { distance($0.end) < distance($1.end) }) {
            Text("Intervall bis \(item.end, format: .monitorTime) · \(item.requests) Abrufe · \(item.localHits) Cache-Treffer · \(item.failed) fehlgeschlagen")
                .font(.callout)
        } else if let point = points.min(by: { distance($0.time) < distance($1.time) }) {
            HStack {
                Text(point.time, format: .monitorTime)
                if kind == .load, let fill = point.fill {
                    Text("\(fill.active) aktiv · \(fill.queued) wartend")
                } else {
                    Text("\(displayGiB(point.availableGiB)) frei")
                }
            }
            .font(.callout)
        }
    }

    private func distance(_ time: Date) -> TimeInterval {
        abs(time.timeIntervalSince(selection ?? .distantFuture))
    }
}

private struct MetricTable: View {
    let kind: MetricKind
    let samples: [MetricSample]
    let results: [ResultInterval]

    var body: some View {
        if kind == .results {
            Table(results) {
                TableColumn("Intervallende") { item in Text(item.end, format: .monitorTime) }
                TableColumn("Abrufe") { item in Text(item.requests.formatted()) }
                TableColumn("Cache-Treffer") { item in Text(item.localHits.formatted()) }
                TableColumn("Fehlgeschlagen") { item in Text(item.failed.formatted()) }
            }
        } else {
            Table(samples) {
                TableColumn("Zeit") { point in Text(point.time, format: .monitorTime) }
                if kind == .load {
                    TableColumn("Aktive Fills") { point in Text(point.fill.map { $0.active.formatted() } ?? "—") }
                    TableColumn("Wartend") { point in Text(point.fill.map { $0.queued.formatted() } ?? "—") }
                    TableColumn("Fill-Limit") { point in Text(point.fill?.maxConcurrentFills?.formatted() ?? "—") }
                } else {
                    TableColumn("Freier Speicher") { point in Text(displayGiB(point.availableGiB)) }
                    TableColumn("Mindestreserve") { point in Text(displayGiB(MetricSample.gibibytes(point.minimumFreeBytes))) }
                }
            }
        }
    }
}

private struct CounterTable: View {
    let fill: FillMetrics?

    var body: some View {
        Text(MetricKind.counters.title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
        if let fill {
            let rows = [
                Counter("Abgeschlossene Fills", fill.completed), Counter("Fehlgeschlagene Fills", fill.failed),
                Counter("Spitzenwert der Warteschlange", fill.queuePeak), Counter("In die Warteschlange aufgenommen", fill.queueAdmissions),
                Counter("Wartezeit überschritten", fill.queueTimeouts), Counter("Warteschlangenlimit erreicht", fill.queueRejections),
                Counter("Wegen Speicherreserve abgelehnt", fill.storageRejections),
                Counter("Wartezeit gesamt", Self.seconds(fill.queueWaitMilliseconds / 1000)),
                Counter("Wartezeit im Mittel", fill.queueAdmissions > 0
                        ? Self.seconds(fill.queueWaitMilliseconds / Double(fill.queueAdmissions) / 1000) : "—")
            ]
            Table(rows) {
                TableColumn("Messwert", value: \.title)
                TableColumn("Wert", value: \.value)
            }
            .frame(height: 286)
        } else {
            ContentUnavailableView("Helper-Metriken nicht verfügbar", systemImage: "server.rack")
        }
    }

    private static func seconds(_ amount: Double) -> String {
        amount.formatted(.number.precision(.fractionLength(2))) + " s"
    }
}

private struct Counter: Identifiable {
    let title: String
    let value: String
    var id: String { title }

    init(_ title: String, _ value: String) {
        self.title = title
        self.value = value
    }

    init(_ title: String, _ value: Int) { self.init(title, value.formatted()) }
}

private extension CacheFolderIssue {
    var explanation: String {
        switch reason {
        case .permissions: "Die Zugriffsrechte des Ordners entsprechen nicht den Anforderungen des Cache-Dienstes."
        case .ownership: "Der Ordner gehört nicht dem Systemaccount des Cache-Dienstes."
        case .accessDenied: "Der Cache-Dienst kann auf den Ordner nicht zugreifen."
        }
    }
}

private struct CacheFolderRepairControls: View {
    let model: LiveMeasurements
    let issue: CacheFolderIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(issue.path).font(.caption).textSelection(.enabled)
            if issue.repairable {
                HStack {
                    Button("Ordnerberechtigungen reparieren") { Task { await model.repairCacheFolder() } }
                        .disabled(!model.canRepairCacheFolder)
                    if model.repairingFolder {
                        ProgressView().controlSize(.small).accessibilityLabel("Reparatur läuft")
                    }
                }
            }
            if let feedback = model.folderRepairMessage {
                Text(feedback).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct ServicesView: View {
    let model: LiveMeasurements

    var body: some View {
        Form {
            if let issue = model.cacheFolderIssue {
                Section("Cache-Ordner blockiert den Start") {
                    Label(issue.explanation, systemImage: "folder.badge.gearshape")
                    CacheFolderRepairControls(model: model, issue: issue)
                }
            }
            Section("Betrieb") {
                LabeledContent {
                    gatewayState
                } label: {
                    Label("Gateway", systemImage: "network")
                }
                LabeledContent {
                    helperState
                } label: {
                    Label("Helper", systemImage: "arrow.down.to.line")
                }

                if model.gateway != nil || model.helper != nil {
                    DisclosureGroup("Technische Details") {
                        technicalDetails
                    }
                }
            }
            if BackgroundServices.isBundled { BackgroundServicesSection() }
        }
        .formStyle(.grouped)
    }

    private var gatewayState: ServiceStateLabel {
        guard let gateway = model.gateway else { return unavailableState }
        switch gateway.gatewayAvailability {
        case .draining: return ServiceStateLabel("MDM-Pause · Downloads laufen aus", .warning)
        case .paused: return ServiceStateLabel("Durch MDM pausiert", .paused)
        case .expired: return ServiceStateLabel("Zertifikat abgelaufen", .warning)
        case nil: break
        }
        if gateway.cacheFolderIssue != nil { return ServiceStateLabel("Start blockiert", .warning) }
        if let status = gateway.cache {
            return status.ready ? ServiceStateLabel("Bereit", .available) : ServiceStateLabel("Nicht bereit", .warning)
        }
        return switch model.state {
        case .applyingSettings: ServiceStateLabel("Wird eingerichtet …", .waiting)
        case .activationFailed: ServiceStateLabel("Aktivierung fehlgeschlagen", .warning)
        case .unconfigured: ServiceStateLabel("Einrichtung nötig", .warning)
        default: ServiceStateLabel("Erreichbar · HTTPS noch nicht bereit", .waiting)
        }
    }

    private var helperState: ServiceStateLabel {
        guard let helper = model.helper else { return unavailableState }
        if helper.cacheFolderIssue != nil { return ServiceStateLabel("Start blockiert", .warning) }
        return ServiceStateLabel("Erreichbar", .available)
    }

    private var unavailableState: ServiceStateLabel {
        model.state == .loading ? ServiceStateLabel("Wird geprüft …", .waiting) :
            ServiceStateLabel("Nicht erreichbar", .warning)
    }

    @ViewBuilder private var technicalDetails: some View {
        if let gateway = model.gateway {
            LabeledContent("Gateway-UID", value: String(gateway.uid))
            if let reachable = gateway.helperReachable {
                LabeledContent("Helper-Socket", value: reachable ? "Erreichbar" : "Nicht erreichbar")
            }
            if let cache = gateway.cache {
                LabeledContent("HTTPS", value: cache.tls ? "Aktiv" : "Inaktiv")
            }
        }
        if let helper = model.helper {
            LabeledContent("Helper-UID", value: String(helper.uid))
            if let limit = helper.fillLimit {
                LabeledContent("Max. parallele Downloads", value: limit.effective.formatted())
            }
        }
    }
}

private func displayGiB(_ value: Double?) -> String {
    value.map { $0.formatted(.number.precision(.fractionLength(1))) + " GiB" } ?? "—"
}
