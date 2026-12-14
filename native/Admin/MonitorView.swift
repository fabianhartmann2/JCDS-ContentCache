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
    let preferences: AdminPreferences
    @Bindable var navigation: AdminNavigation
    @Environment(\.openSettings) private var openSettings
    @AppStorage("setupAssistantDeferred") private var setupDeferred = false
    @AppStorage("setupAssistantCompletedConfiguration") private var completedConfiguration = ""
    @AppStorage("setupAssistantVerifiedClient") private var verifiedClient = ""
    @AppStorage("setupAssistantAcceptedBootstrap") private var acceptedBootstrap = ""
    @State private var consideredFirstRun = false
    @State private var settingsAfterSetup: PreferencePane?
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
            MonitorDetail(destination: destination ?? .overview, model: model, range: range,
                          setupAction: setupAction, showSettings: showSettings,
                          showServices: { destination = .services })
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
        .onChange(of: setupEvidence.initialSetupNeeded, initial: true) { _, needed in
            guard !consideredFirstRun, let needed else { return }
            consideredFirstRun = true
            if needed && !setupDeferred && completedConfiguration.isEmpty {
                navigation.openSetup()
            }
        }
        .sheet(isPresented: $navigation.showsSetup, onDismiss: {
            if let pane = settingsAfterSetup {
                settingsAfterSetup = nil
                showSettings(pane)
            }
        }) {
            SetupAssistant(monitor: model, preferences: preferences, requestedStep: navigation.requestedStep,
                           showServices: {
                               destination = .services
                               navigation.showsSetup = false
                           }, showSettings: { pane, step in
                               navigation.settingsReturnStep = step
                               settingsAfterSetup = pane
                               navigation.showsSetup = false
                           }, dismiss: { navigation.showsSetup = false })
        }
    }

    private var setupEvidence: SetupEvidence { SetupEvidence(gateway: model.gateway, helper: model.helper) }

    private var setupAction: SetupAction? {
        guard model.state != .loading, setupEvidence.configurationID != completedConfiguration else { return nil }
        let allowBootstrap = setupEvidence.configurationID == acceptedBootstrap
        if setupEvidence.clientTestAvailable(allowBootstrap: allowBootstrap) && setupEvidence.configurationID != verifiedClient {
            return SetupAction(title: "Client-Test öffnen") { navigation.openSetup(at: .client) }
        }
        return SetupAction(title: "Einrichtung öffnen") { navigation.openSetup() }
    }

    private func showSettings(_ pane: PreferencePane) {
        navigation.settingsPane = pane
        openSettings()
    }

    private var rangePicker: some View {
        Picker("Zeitraum", selection: $range) {
            ForEach(ObservationRange.allCases) { span in Text(span.rawValue).tag(span) }
        }.help("Zeitraum der Messwerte und Events")
    }
}

private struct SetupAction {
    let title: String
    let perform: () -> Void
}

private struct MonitorDetail: View {
    let destination: Destination
    let model: LiveMeasurements
    let range: ObservationRange
    let setupAction: SetupAction?
    let showSettings: (PreferencePane) -> Void
    let showServices: () -> Void

    private var history: LiveMeasurements.History? {
        guard let history = model.historySnapshot, history.range == range else { return nil }
        return history
    }

    private var action: SetupAction? {
        guard model.state != .loading else { return nil }
        switch model.state {
        case .paused, .draining: return SetupAction(title: "Dienste öffnen", perform: showServices)
        default: break
        }
        if model.gateway == nil || model.helper == nil || model.gateway?.helperReachable == false {
            return SetupAction(title: "Dienste öffnen", perform: showServices)
        }
        let settings = model.helper?.settings
        let tls = model.gateway?.tlsIdentity
        let invalidTLS = !Set([CacheSetting.gatewayHostname, .tlsSANs, .tlsCertificateSHA256, .tlsCertificateBundlePEMBase64]
            .map(\.rawValue)).isDisjoint(with: settings?.invalidKeys ?? [])
        let setup = SetupEvidence(gateway: model.gateway, helper: model.helper)
        let needsJamf = settings != nil && !setup.jamfConfigured
        if model.tlsWarning != nil || invalidTLS || (tls?.change != nil && !needsJamf) {
            return SetupAction(title: "TLS-Einstellungen öffnen") { showSettings(.tls) }
        }
        if model.state == .unconfigured || needsJamf {
            return SetupAction(title: "Jamf-Einstellungen öffnen") { showSettings(.jamf) }
        }
        if model.state == .activationFailed || model.state == .notReady {
            return SetupAction(title: "Dienste öffnen", perform: showServices)
        }
        return nil
    }

    var body: some View {
        if destination == .services {
            ServicesView(model: model, showTLS: { showSettings(.tls) })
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
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if model.gateway != nil || history != nil {
                    if let action {
                        let helperUnavailable = model.gateway != nil &&
                            (model.helper == nil || model.gateway?.helperReachable == false)
                        let message = if helperUnavailable {
                            "Helper nicht erreichbar"
                        } else if action.title == "TLS-Einstellungen öffnen", let warning = model.tlsWarning {
                            warning.detail
                        } else {
                            model.state.title
                        }
                        notice(message, action: action)
                    }
                    if destination == .overview, let setupAction {
                        notice("Ersteinrichtung", action: setupAction)
                    }
                    dashboard
                } else {
                    placeholder
                }
            }
            .task(id: range) { await model.pollObservations(range) }
        }
    }

    private func notice(_ title: String, action: SetupAction) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button(action.title, action: action.perform)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.25))
    }

    @ViewBuilder private var dashboard: some View {
        if let history {
            let freshness = DataFreshness(updated: history.receivedAt,
                                          stale: model.failedRange == range || model.gateway == nil)
            if destination == .overview {
                ObservabilityOverview(snapshot: history.snapshot, state: model.state, freshness: freshness,
                                      activeClientDownloads: model.gateway?.cache?.traffic?.activeDownloads,
                                      activeJCDSDownloads: model.gateway?.cache?.helper?.activeDownloads)
            } else {
                ObservationMeasurements(snapshot: history.snapshot, model: model, latest: model.latest, range: range,
                                        freshness: freshness)
            }
        } else if model.failedRange == range {
            ContentUnavailableView {
                Label("Messwertverlauf nicht verfügbar", systemImage: "chart.xyaxis.line")
            } description: {
                Text("Für «\(range.rawValue)» konnten keine Messwerte geladen werden.")
            } actions: {
                Button("Erneut versuchen") { Task { await model.refreshObservations(range) } }
            }
        } else {
            ProgressView("Messwerte für «\(range.rawValue)» werden geladen")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var placeholder: some View {
        if model.state == .loading || model.state == .applyingSettings {
            ProgressView(model.state.title).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label(model.state.title, systemImage: "chart.xyaxis.line")
            } actions: {
                if let action { Button(action.title, action: action.perform) }
                if destination == .overview, let setupAction {
                    Button(setupAction.title, action: setupAction.perform)
                }
            }
        }
    }
}

struct DataFreshness {
    let updated: Date
    let stale: Bool
}

struct MonitorHeading: View {
    let title: String
    let state: FeedState
    let freshness: DataFreshness

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text("Dienst: \(state.title)")
                } icon: {
                    Image(systemName: state.statusStyle.symbol)
                        .foregroundStyle(state.statusStyle.color)
                        .accessibilityHidden(true)
                }
                if freshness.stale {
                    Label {
                        Text("Messwerte: veraltet · zuletzt geladen \(freshness.updated, format: .observabilityDateTime)")
                    } icon: {
                        Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange).accessibilityHidden(true)
                    }
                } else {
                    Text("Messwerte: zuletzt geladen \(freshness.updated, format: .monitorTime)")
                        .foregroundStyle(.secondary)
                }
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
    @State private var selection = ChartIntervalSelection()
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
                           selection: $selection, readout: readout)
                    .frame(height: 218)
                    .accessibilityLabel(kind.title)
                PlotLegend(kind: kind)
                ChartIntervalReadout(text: readout, pinned: selection.pinned != nil)
            }
        }
        .onChange(of: kind) { selection = ChartIntervalSelection() }
        .onChange(of: range) { selection = ChartIntervalSelection() }
        .onChange(of: showsTable) { selection = ChartIntervalSelection() }
    }

    private var readout: String? {
        guard let time = selection.time else { return nil }
        if let item = results.first(where: { $0.midpoint == time }) {
            return "Bis \(item.end.formatted(.monitorTime)) · \(item.requests) Abrufe · \(item.localHits) Cache-Treffer · \(item.failed) fehlgeschlagen"
        }
        guard let point = points.first(where: { $0.time == time }) else { return nil }
        let stamp = point.time.formatted(.observabilityDateTime)
        if kind == .load, let fill = point.fill {
            return "\(stamp) · \(fill.active) aktiv · \(fill.queued) wartend · Limit \(fill.maxConcurrentFills?.formatted() ?? "—")"
        }
        return "\(stamp) · \(displayGiB(point.availableGiB)) frei · Reserve \(displayGiB(MetricSample.gibibytes(point.minimumFreeBytes)))"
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
    @Binding var selection: ChartIntervalSelection
    let readout: String?

    var body: some View {
        Chart {
            ForEach(points) { point in pointMarks(point) }
            ForEach(results) { interval in
                let midpoint = interval.midpoint
                BarMark(x: .value("Intervall", midpoint), y: .value("Abrufe", interval.requests), width: .fixed(12))
                    .foregroundStyle(Color.blue)
                    .accessibilityLabel("Paketabrufe")
                PointMark(x: .value("Intervall", midpoint), y: .value("Abrufe", interval.localHits))
                    .symbol(.diamond)
                    .foregroundStyle(Color.orange)
                    .accessibilityLabel("Cache-Treffer")
            }
            if let time = selection.time {
                RuleMark(x: .value("Auswahl", time))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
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
        .modifier(ChartIntervalInteraction(selection: $selection,
                                           times: kind == .results ? results.map(\.midpoint) : points.map(\.time),
                                           readout: readout))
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

private extension ResultInterval {
    var midpoint: Date { start.addingTimeInterval(end.timeIntervalSince(start) / 2) }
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

private extension FeedState {
    var statusStyle: ServiceStateLabel.State {
        switch self {
        case .live: .available
        case .httpsUnavailable, .expired: .blocked
        case .paused: .paused
        case .loading, .empty, .applyingSettings: .waiting
        default: .warning
        }
    }
}

private struct ServicesView: View {
    let model: LiveMeasurements
    let showTLS: () -> Void
    @State private var confirmPause = false

    var body: some View {
        Form {
            if let issue = model.cacheFolderIssue {
                Section("Cache-Ordner blockiert den Start") {
                    Label(issue.explanation, systemImage: "folder.badge.gearshape")
                    CacheFolderRepairControls(model: model, issue: issue)
                }
            }
            Section("Betrieb") {
                ServiceStatusRow(title: "Gateway", icon: "network", status: gatewayState)
                gatewayPauseControls
                if let warning = model.tlsWarning {
                    VStack(alignment: .leading, spacing: 6) {
                        Label {
                            Text(warning == .bootstrap ? "Für den regulären Betrieb ein signiertes Serverzertifikat einrichten."
                                 : warning.detail)
                        } icon: {
                            Image(systemName: warning.blocksHTTPS ? "xmark.circle" : "exclamationmark.triangle")
                                .foregroundStyle(warning.blocksHTTPS ? Color.red : Color.orange)
                                .accessibilityHidden(true)
                        }
                        Button("TLS-Einstellungen öffnen", action: showTLS)
                            .buttonStyle(.link)
                    }
                    .font(.callout)
                }
                ServiceStatusRow(title: "Helper", icon: "arrow.down.to.line", status: helperState)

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

    @ViewBuilder private var gatewayPauseControls: some View {
        if let policy = model.gatewayPause {
            if policy.isManaged {
                Label("Pause durch MDM verwaltet", systemImage: "lock")
                    .foregroundStyle(.secondary)
                if policy.managedPaused == nil {
                    Text("Der verwaltete Wert für die Pause ist ungültig.").foregroundStyle(.orange)
                }
            } else {
                HStack {
                    if policy.isPaused {
                        Button("Cache fortsetzen") { Task { await model.setGatewayPaused(false) } }
                    } else {
                        Button("Cache pausieren …") { confirmPause = true }
                    }
                    if model.updatingGatewayPause {
                        ProgressView().controlSize(.small).accessibilityLabel("Cache-Status wird geändert")
                    }
                }
                .disabled(!model.canChangeGatewayPause)
                .alert("Cache pausieren?", isPresented: $confirmPause) {
                    Button("Abbrechen", role: .cancel) {}
                    Button("Cache pausieren") { Task { await model.setGatewayPaused(true) } }
                } message: {
                    Text("Der Cache nimmt keine neuen HTTPS-Anfragen mehr an. Laufende Anfragen erhalten bis zu 30 Sekunden zum Abschliessen. Die Pause bleibt bis zum Fortsetzen aktiv.")
                }
            }
        }
        if let message = model.gatewayPauseMessage {
            Text(message).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var gatewayState: ServiceStateLabel {
        guard let gateway = model.gateway else { return unavailableState }
        if gateway.cacheFolderIssue != nil { return ServiceStateLabel("Start blockiert", .warning) }
        return ServiceStateLabel(LocalizedStringKey(model.state.title), model.state.statusStyle)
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
