import AppKit
import Charts
import SwiftUI

struct ObservabilityOverview: View {
    let snapshot: ObservationSnapshot
    let state: FeedState
    let activity: DownloadActivity
    @State private var showsPressure = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                MonitorHeading(title: "Cache-Übersicht", state: state, updated: snapshot.interval.end)
                if state == .offline { StaleDataNotice() }
                VStack(alignment: .leading, spacing: 10) {
                    Text("Laufende Downloads").font(.headline).accessibilityAddTraits(.isHeader)
                    HStack(spacing: 14) {
                        SummaryValue(title: "An Clients", value: state == .offline ? "—" : activity.current.clients.formatted(),
                                     detail: "Paketübertragungen")
                        SummaryValue(title: "Von JCDS", value: state == .offline ? "—" : activity.current.jcds.formatted(),
                                     detail: "Abrufe vom Ursprung")
                    }
                }
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        requestsSummary
                        cacheSummary
                        downloadsSummary
                        sharedSummary
                        Divider()
                        pressureButton
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .top, spacing: 14) {
                            requestsSummary
                            cacheSummary
                            pressureButton
                        }
                        HStack(alignment: .top, spacing: 14) {
                            downloadsSummary
                            sharedSummary
                        }
                    }
                }
                Divider()
                OverviewTimeSeries(interval: snapshot.interval, requestIntervalMinutes: snapshot.intervalMinutes,
                                   demand: snapshot.demand, activity: activity)
                Divider()
                subnetChart
            }
            .monitorPadding()
        }
        .sheet(isPresented: $showsPressure) {
            CachePressureExplanation(pressure: snapshot.pressure)
        }
    }

    private var requestsSummary: some View {
        SummaryValue(title: "Paketabrufe", value: snapshot.requests.formatted(), detail: "Im Zeitraum")
    }

    private var cacheSummary: some View {
        SummaryValue(title: "Cache-Treffer", value: snapshot.localHits.formatted(), detail: "Aus lokalem Cache")
    }

    private var downloadsSummary: some View {
        SummaryValue(title: "JCDS-Downloads", value: snapshot.downloads.formatted(), detail: "Beim Ursprung gestartet")
    }

    private var sharedSummary: some View {
        SummaryValue(title: "Geteilte Abrufe", value: snapshot.sharedRequests.formatted(), detail: "Laufenden Download geteilt")
    }

    private var pressureButton: some View {
        Button { showsPressure = true } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Cache-Druck").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    Text("\(snapshot.pressure.percent) %").font(.title.weight(.semibold)).monospacedDigit()
                    Text("Maximum im Zeitraum").font(.caption).foregroundStyle(.secondary)
                }
                Image(systemName: "info.circle").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .help("Berechnung des Cache-Drucks anzeigen")
    }

    private var subnetChart: some View {
        VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Paketabrufe nach Quellnetz").font(.headline).accessibilityAddTraits(.isHeader)
                Text("Automatisch gruppiert · IPv4 /24 · IPv6 /64").font(.caption).foregroundStyle(.secondary)
            }
            Chart(snapshot.subnets) { item in
                BarMark(x: .value("Paketabrufe", item.requests), y: .value("Subnetz", item.prefix))
                    .foregroundStyle(Color.accentColor.opacity(0.8))
                    .annotation(position: .trailing, alignment: .leading) {
                        Text(item.requests.formatted()).font(.callout).monospacedDigit()
                    }
                    .accessibilityLabel(item.prefix)
                    .accessibilityValue(Text("\(item.requests) Paketabrufe"))
            }
            .chartXAxis(.hidden)
            .chartYAxis { AxisMarks(position: .leading) }
            .chartYScale(domain: snapshot.subnets.map(\.prefix))
            .chartXScale(range: .plotDimension(endPadding: 68))
            .frame(height: max(62, CGFloat(snapshot.subnets.count) * 32))
        }
    }
}

private struct OverviewTimeSeries: View {
    private enum Diagram {
        case requests, downloads
    }

    let interval: DateInterval
    let requestIntervalMinutes: Int
    let demand: [DemandInterval]
    let activity: DownloadActivity
    @State private var diagram = Diagram.requests
    @State private var selectedTime: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("Zeitverlauf").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Diagramm im Zeitverlauf", selection: $diagram) {
                    Text("Paketabrufe").tag(Diagram.requests)
                    Text("Laufende Downloads").tag(Diagram.downloads)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            switch diagram {
            case .requests:
                Text(requestIntervalMinutes == 1_440 ? "Anzahl pro Tag" : "Anzahl pro \(requestIntervalMinutes) Min.")
                    .font(.caption).foregroundStyle(.secondary)
                demandChart
                HStack(spacing: 16) {
                    Label("Cache-Treffer", systemImage: "minus").foregroundStyle(.blue)
                    Label("JCDS-Downloads", systemImage: "ellipsis").foregroundStyle(.orange)
                }
                .font(.caption)
                if let point = nearestReadout {
                    Text("\(point.time, format: .observabilityDateTime) · \(point.requests) Paketabrufe · \(point.cacheHits) Treffer · \(point.downloads) JCDS-Downloads · \(point.sharedRequests) geteilt")
                        .font(.callout).foregroundStyle(.secondary)
                }
            case .downloads:
                DownloadActivityView(activity: activity, selection: $selectedTime)
            }
        }
        .onChange(of: interval) { selectedTime = nil }
    }

    private var nearestReadout: DemandInterval? {
        guard let selectedTime else { return nil }
        return demand.min { abs($0.time.timeIntervalSince(selectedTime)) < abs($1.time.timeIntervalSince(selectedTime)) }
    }

    private var demandChart: some View {
        Chart {
            ForEach(demand) { point in
                LineMark(x: .value("Intervall", point.time), y: .value("Anzahl", point.cacheHits),
                         series: .value("Serie", "Cache-Treffer"))
                    .foregroundStyle(Color.blue)
                    .accessibilityLabel("Cache-Treffer")
                LineMark(x: .value("Intervall", point.time), y: .value("Anzahl", point.downloads),
                         series: .value("Serie", "JCDS-Downloads"))
                    .foregroundStyle(Color.orange)
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [6, 3]))
                    .accessibilityLabel("JCDS-Downloads")
            }
            if let nearestReadout {
                RuleMark(x: .value("Auswahl", nearestReadout.time)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
        .chartXScale(domain: interval.start...interval.end, range: .plotDimension(endPadding: 24))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                AxisGridLine()
                if interval.duration > 86_400 {
                    AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                } else {
                    AxisValueLabel(format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                }
            }
        }
        .chartYAxis { AxisMarks(position: .leading) }
        .chartXSelection(value: $selectedTime)
        .frame(height: 208)
        .accessibilityLabel("Cache-Treffer und JCDS-Downloads im Zeitverlauf")
        .accessibilityHint("Wähle einen Zeitpunkt im Diagramm, um die Werte für dieses Intervall zu sehen.")
    }

}

private struct CachePressureExplanation: View {
    let pressure: CachePressure
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cache-Druck").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Label("\(pressure.percent) % · \(pressure.explanation)", systemImage: "internaldrive")
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                row("100 %", "Anfragen wegen Platzmangel abgelehnt")
                row("80 %", "Inhalte innerhalb eines Tages nach Aufnahme verdrängt")
                row("60 %", "Inhalte innerhalb von sieben Tagen verdrängt")
                row("40 %", "Inhalte innerhalb von 30 Tagen verdrängt")
                row("20 %", "Ältere Inhalte verdrängt")
                row("0 %", "Keine der genannten Bedingungen")
            }
            HStack {
                Link("Apple-Dokumentation", destination: URL(string: "https://support.apple.com/de-ch/guide/deployment/dep0504346e1/web")!)
                Spacer()
                Button("Fertig") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 505)
    }

    private func row(_ percent: String, _ text: String) -> some View {
        GridRow {
            Text(percent).monospacedDigit().gridColumnAlignment(.trailing)
            Text(text).foregroundStyle(.secondary)
        }
    }
}

struct ObservationMeasurements: View {
    enum Group: String, CaseIterable, Identifiable {
        case network = "Netzwerk", packages = "Pakete", fills = "Fills und Speicher"
        var id: Self { self }
    }

    let snapshot: ObservationSnapshot
    let range: ObservationRange
    let state: FeedState
    @State private var group = CommandLine.arguments.contains("--package-review") ? Group.packages : .network

    var body: some View {
        if group == .packages {
            VStack(alignment: .leading, spacing: 17) {
                heading
                PackageTelemetry(snapshot: snapshot, cacheReachable: state != .offline)
            }
            .monitorPadding()
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    heading
                    if group == .network {
                        NetworkTelemetry(snapshot: snapshot)
                    } else {
                        FillMeasurementsContent(range: range.legacy)
                    }
                }
                .monitorPadding()
            }
        }
    }

    @ViewBuilder private var heading: some View {
        MonitorHeading(title: "Cache-Messwerte", state: state, updated: snapshot.interval.end)
        if state == .offline { StaleDataNotice() }
        Picker("Messwertgruppe", selection: $group) {
            ForEach(Group.allCases) { choice in Text(choice.rawValue).tag(choice) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }
}

private struct NetworkTelemetry: View {
    let snapshot: ObservationSnapshot
    @State private var interfaceID = "en0"

    var body: some View {
        let link = snapshot.links.first { $0.id == interfaceID }
        let samples = snapshot.linkSamples[interfaceID, default: []]
        let incidents = snapshot.incidents.filter { $0.interface == interfaceID }
        HStack {
            Text("Netzwerkauslastung").font(.headline).accessibilityAddTraits(.isHeader)
            Spacer()
            Picker("Netzwerkschnittstelle", selection: $interfaceID) {
                ForEach(snapshot.links) { link in Text(link.name).tag(link.id) }
            }.labelsHidden().fixedSize()
        }
        if let capacity = link?.megabitsPerSecond {
            let sampledPeak = samples.map { max($0.receive, $0.send) }.max() ?? 0
            let percent = max(sampledPeak, incidents.map(\.peak).max() ?? 0) / capacity
            HStack(alignment: .top, spacing: 20) {
                SummaryValue(title: "Ausgehandelter Link", value: capacity.formatted() + " Mbit/s", detail: "Je Richtung")
                SummaryValue(title: "Spitze", value: percent.formatted(.percent.precision(.fractionLength(0))), detail: "Empfang oder Versand")
                SummaryValue(title: "Hohe Auslastung", value: incidents.count.formatted(), detail: "Ereignisse im Zeitraum")
            }
        } else {
            Label("Linkrate unbekannt. Die Durchsatzmessung bleibt verfügbar.", systemImage: "info.circle")
                .foregroundStyle(.secondary)
        }
        networkChart(samples: samples, capacity: link?.megabitsPerSecond)
        HStack(spacing: 15) {
            Label("Empfang", systemImage: "minus").foregroundStyle(.blue)
            Label("Versand", systemImage: "ellipsis").foregroundStyle(.orange)
            if link?.megabitsPerSecond != nil {
                Label("Schwelle \(ObservationFeed.threshold) %", systemImage: "line.horizontal.3")
                    .foregroundStyle(.secondary)
            }
        }.font(.caption)
        Divider()
        Text("Engpassereignisse").font(.headline).accessibilityAddTraits(.isHeader)
        if incidents.isEmpty {
            Text(link?.megabitsPerSecond == nil ? "Ohne Linkrate lässt sich die Auslastung nicht einstufen." :
                "Im gewählten Zeitraum wurde kein anhaltender Engpass erfasst.").foregroundStyle(.secondary)
        } else {
            Table(incidents) {
                TableColumn("Beginn") { incident in Text(incident.started, format: .observabilityDateTime) }
                TableColumn("Richtung") { incident in Text(incident.direction.rawValue) }
                TableColumn("Dauer") { incident in Text(incident.duration, format: .number.precision(.fractionLength(0))) + Text(" s") }
                TableColumn("Spitze") { incident in
                    Text("\(Int(incident.peak)) Mbit/s · \((incident.peak / incident.capacity).formatted(.percent.precision(.fractionLength(0))))")
                }
            }
            .frame(height: 138)
        }
    }

    private func networkChart(samples: [LinkSample], capacity: Double?) -> some View {
        Chart {
            ForEach(samples) { sample in
                LineMark(x: .value("Zeit", sample.time), y: .value("Mbit/s", sample.receive),
                         series: .value("Richtung", "Empfang"))
                    .foregroundStyle(Color.blue)
                LineMark(x: .value("Zeit", sample.time), y: .value("Mbit/s", sample.send),
                         series: .value("Richtung", "Versand"))
                    .foregroundStyle(Color.orange).lineStyle(StrokeStyle(lineWidth: 2, dash: [6, 3]))
            }
            if let capacity {
                RuleMark(y: .value("Schwelle", capacity * Double(ObservationFeed.threshold) / 100))
                    .foregroundStyle(.secondary).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }
        }
        .chartYAxis { AxisMarks(position: .leading) }
        .chartYAxisLabel("Mbit/s")
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                AxisGridLine()
                if snapshot.interval.duration > 86_400 {
                    AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                } else {
                    AxisValueLabel(format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                }
            }
        }
        .frame(height: 185)
        .accessibilityLabel("Empfang und Versand in Megabit pro Sekunde")
    }
}

private struct PackageTelemetry: View {
    let snapshot: ObservationSnapshot
    let cacheReachable: Bool
    @State private var query = ""
    @State private var displayedPackage: PackageDemand?
    @State private var removed: Set<String> = []
    @State private var sortOrder = [KeyPathComparator(\PackageDemand.requests, order: .reverse),
                                    KeyPathComparator(\PackageDemand.package.name)]

    var body: some View {
        let cached = snapshot.packages.filter { inCache($0) }
        HStack(alignment: .top, spacing: 20) {
            SummaryValue(title: "Pakete im Cache", value: cached.count.formatted(), detail: "Aktueller Bestand")
            SummaryValue(title: "Cache-Grösse", value: cached.reduce(Int64(0)) { $0 + $1.package.bytes }.formatted(.byteCount(style: .file)),
                         detail: "Gespeicherte Pakete")
            SummaryValue(title: "Paketabrufe", value: snapshot.requests.formatted(), detail: "Im gewählten Zeitraum")
        }
        Divider()
        HStack {
            Text("Abrufe pro Paket").font(.headline).accessibilityAddTraits(.isHeader)
            Spacer()
            TextField("Paket suchen", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
        }
        let rows = snapshot.packages.filter { query.isEmpty || $0.package.name.localizedStandardContains(query) }
        if rows.isEmpty {
            ContentUnavailableView.search(text: query).frame(maxWidth: .infinity, minHeight: 135, maxHeight: .infinity)
        } else {
            Table(rows.sorted(using: sortOrder), sortOrder: $sortOrder) {
                TableColumn("Paket", value: \.package.name) { row in
                    Button { displayedPackage = row } label: {
                        Text(row.package.name).lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(.link)
                    .help(row.package.name)
                }
                TableColumn("Abrufe", value: \.requests) { row in Text(row.requests.formatted()).monospacedDigit() }
                    .width(min: 56, ideal: 74, max: 88)
                TableColumn("Grösse", value: \.package.bytes) { row in
                    Text(row.package.bytes, format: .byteCount(style: .file))
                }
                .width(min: 72, ideal: 90, max: 104)
                TableColumn("Im Cache") { row in
                    Label(inCache(row) ? "Ja" : "Nein", systemImage: inCache(row) ? "checkmark.circle" : "minus.circle")
                }.width(min: 64, ideal: 80, max: 96)
            }
            .frame(minHeight: 135, maxHeight: .infinity)
            .sheet(item: $displayedPackage) { row in
                PackageDetailPreview(row: row, timestamp: snapshot.interval.end,
                                     cached: inCache(row), removed: removed.contains(row.id),
                                     cacheReachable: cacheReachable) {
                    _ = removed.insert(row.id)
                }
            }
        }
    }

    private func inCache(_ row: PackageDemand) -> Bool {
        row.package.cached && !removed.contains(row.id)
    }
}

private struct PackageDetailPreview: View {
    let row: PackageDemand
    let timestamp: Date
    let cached: Bool
    let removed: Bool
    let cacheReachable: Bool
    let remove: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmsRemoval = false
    @State private var working = false
    @State private var removalError = false

    private var inUse: Bool { row.id == "Browser-Update.pkg" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(row.package.name).font(.title2.weight(.semibold)).textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                Label(removed ? "Aus Cache entfernt" : cached ? "Im Cache" : "Nicht im Cache",
                      systemImage: cached ? "checkmark.circle.fill" : "archivebox")
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            Form {
                Section("Paket") {
                    LabeledContent("Dateigrösse") {
                        Text(row.package.bytes, format: .byteCount(style: .file, includesActualByteCount: true))
                    }
                    LabeledContent("Abrufe im Zeitraum", value: row.requests.formatted())
                    LabeledContent("Quelle", value: "JCDS")
                }
                if cached {
                    Section("Cache-Metadaten") {
                        LabeledContent("Gespeichert am") {
                            Text(timestamp.addingTimeInterval(-86_400 * 3), format: .dateTime.day().month().year().hour().minute())
                        }
                        LabeledContent("Letzter Zugriff") {
                            Text(timestamp.addingTimeInterval(-260), format: .dateTime.day().month().year().hour().minute())
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text("SHA3-512")
                                Spacer()
                                Button("Prüfsumme kopieren", systemImage: "doc.on.doc") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(Self.exampleDigest, forType: .string)
                                }
                                .labelStyle(.iconOnly)
                                .help("Vollständige SHA3-512-Prüfsumme kopieren")
                            }
                            Text(verbatim: Self.exampleDigest.prefix(64) + "\n" + Self.exampleDigest.dropFirst(64))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(Text(verbatim: Self.exampleDigest))
                        }
                    }
                }
                if !cacheReachable {
                    Label("Cache-Dienst nicht erreichbar", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                if removalError {
                    Label("Das Paket wird gerade ausgeliefert. Versuche es nach dem Download erneut.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Aus Cache entfernen …", role: .destructive) { confirmsRemoval = true }
                    .disabled(!cached || !cacheReachable || working)
                if working { ProgressView().controlSize(.small).accessibilityLabel("Paket wird entfernt") }
                Spacer()
                Button("Fertig") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working)
            }
            .padding(16)
        }
        .frame(width: 510, height: cached ? 530 : 365)
        .alert("Paket aus Cache entfernen?", isPresented: $confirmsRemoval) {
            Button("Abbrechen", role: .cancel) {}
            Button("Entfernen", role: .destructive, action: requestRemoval)
        } message: {
            Text("Die lokale Kopie von «\(row.package.name)» wird entfernt. Beim nächsten Abruf lädt der Cache das Paket erneut von JCDS.")
        }
    }

    private func requestRemoval() {
        working = true
        removalError = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            working = false
            if inUse { removalError = true } else { remove() }
        }
    }

    private static let exampleDigest = "0695d8a887ed5557866828908b3f48b7e4f04b6f1e081a47ba2fa46b7e85c813"
        + "130fd29136166bdd41f08c38f70d5ab65ab535c001c06e904871dc4de3f7f7fe"
}

extension FormatStyle where Self == Date.FormatStyle {
    static var observabilityDateTime: Date.FormatStyle {
        .dateTime.day().month(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
    }
}

extension View {
    func monitorPadding() -> some View {
        padding(24).frame(maxWidth: 1_040).frame(maxWidth: .infinity, alignment: .top)
    }
}
