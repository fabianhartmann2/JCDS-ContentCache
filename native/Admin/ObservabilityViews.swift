import AppKit
import Charts
import PlatformIPC
import SwiftUI

struct ObservabilityOverview: View {
    let snapshot: ObservationSnapshot
    let state: FeedState
    let freshness: DataFreshness
    let activeClientDownloads: Int?
    let activeJCDSDownloads: Int?
    var readLiveCharts: ((Int) async throws -> LiveChartSnapshot?)?
    @State private var showsPressure = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                MonitorHeading(title: "Cache-Übersicht", state: state, freshness: freshness)
                LiveDownloadSummary(clients: activeClientDownloads, jcds: activeJCDSDownloads)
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
                if let served = snapshot.servedData {
                    Divider()
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Ausgelieferte Daten").font(.headline).accessibilityAddTraits(.isHeader)
                        HStack(alignment: .top, spacing: 14) {
                            servedValue("Gesamt", bytes: served.total)
                            servedValue("Aus dem Cache", bytes: served.cache)
                            if let shared = served.shared {
                                servedValue("Geteilte Downloads", bytes: shared)
                                    .help("Daten an Clients, die einen bereits laufenden JCDS-Download mitnutzen.")
                            }
                            servedValue("Von JCDS", bytes: served.jcds)
                                .help("Daten aus dem laufenden JCDS-Download an den Client, der ihn gestartet hat.")
                        }
                    }
                }
                Divider()
                OverviewTimeSeries(interval: snapshot.interval, requestIntervalMinutes: snapshot.intervalMinutes,
                                   demand: snapshot.demand, activity: snapshot.downloadActivity, readLiveCharts: readLiveCharts)
                Divider()
                subnetChart
            }
            .monitorPadding()
        }
        .sheet(isPresented: $showsPressure) {
            CachePressureExplanation(pressure: snapshot.pressure)
        }
    }

    private func servedValue(_ title: String, bytes: Int64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text(bytes, format: .byteCount(style: .file)).font(.title3.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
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
            if let maximum = snapshot.subnets.map(\.requests).max(), maximum > 0 {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    ForEach(snapshot.subnets) { item in
                        GridRow {
                            Text(item.prefix)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: true, vertical: false)
                            GeometryReader { proxy in
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.accentColor)
                                    .frame(width: proxy.size.width * Double(item.requests) / Double(maximum))
                            }
                            .frame(height: 12)
                            .accessibilityHidden(true)
                            Text(item.requests, format: .number)
                                .monospacedDigit()
                                .gridColumnAlignment(.trailing)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(item.prefix)
                        .accessibilityValue(Text("\(item.requests) Paketabrufe"))
                    }
                }
                .font(.callout)
            } else {
                Text("Für diesen Zeitraum liegen keine Paketabrufe vor.").foregroundStyle(.secondary)
            }
        }
    }
}

private struct OverviewTimeSeries: View {
    private enum Diagram {
        case requests, downloads
    }

    private enum RequestSeries: String, CaseIterable, Identifiable {
        case requests = "Paketabrufe"
        case cache = "Cache-Treffer"
        case downloads = "JCDS-Downloads"

        var id: Self { self }
        var color: Color {
            switch self {
            case .requests: .blue
            case .cache: .teal
            case .downloads: .orange
            }
        }
        var symbol: String { self == .requests ? "minus" : "ellipsis" }
        var stroke: StrokeStyle {
            switch self {
            case .requests: StrokeStyle(lineWidth: 3)
            case .cache: StrokeStyle(lineWidth: 1.5, dash: [6, 3])
            case .downloads: StrokeStyle(lineWidth: 2, dash: [2, 3])
            }
        }
        func count(_ point: DemandInterval) -> Int {
            switch self {
            case .requests: point.requests
            case .cache: point.cacheHits
            case .downloads: point.downloads
            }
        }
    }

    let interval: DateInterval
    let requestIntervalMinutes: Int
    let demand: [DemandInterval]
    let activity: DownloadActivityHistory?
    let readLiveCharts: ((Int) async throws -> LiveChartSnapshot?)?
    @Environment(\.scenePhase) private var scenePhase
    @State private var diagram = Diagram.requests
    @State private var selection = ChartIntervalSelection()
    @State private var chartOffset: Int?
    @State private var detail: (offset: Int, snapshot: LiveChartSnapshot)?
    @State private var failedOffset: Int?

    private var showsLive: Bool { chartOffset != nil }
    private var liveCharts: LiveChartSnapshot? { detail?.offset == chartOffset ? detail?.snapshot : nil }
    private var liveUnavailable: Bool { chartOffset != nil && failedOffset == chartOffset }

    private var chartInterval: DateInterval { (showsLive ? liveCharts?.interval : nil) ?? interval }
    private var chartDemand: [DemandInterval] { showsLive ? liveCharts?.demand ?? [] : demand }
    private var chartActivity: DownloadActivityHistory? { showsLive ? liveCharts?.downloadActivity : activity }
    private var requestIntervalSeconds: Int { showsLive ? 1 : requestIntervalMinutes * 60 }

    private var timeDomain: ClosedRange<Date> {
        let firstRequest = chartDemand.first?.time ?? chartInterval.start
        let firstDownload = chartActivity?.points.first?.start ?? chartInterval.start
        return min(chartInterval.start, firstRequest, firstDownload)...chartInterval.end
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    heading
                    Spacer(minLength: 0)
                    HStack(spacing: 12) { chartControls }
                }
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { chartControls }
                        VStack(alignment: .leading, spacing: 8) { chartControls }
                    }
                }
            }
            if showsLive, liveUnavailable || (chartOffset == 0 && scenePhase != .active) {
                Text(liveUnavailable ? "Sekundenansicht konnte nicht aktualisiert werden." : "Sekundenansicht pausiert.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if showsLive, liveCharts == nil, !liveUnavailable {
                ProgressView("Sekundenwerte werden geladen …")
                    .frame(maxWidth: .infinity, minHeight: 208)
            } else {
                series
            }
        }
        .onChange(of: requestIntervalMinutes) { selection = ChartIntervalSelection() }
        .onChange(of: diagram) { selection = ChartIntervalSelection() }
        .onChange(of: chartOffset) { selection = ChartIntervalSelection() }
        .task(id: scenePhase == .active ? chartOffset : nil) {
            guard let offset = chartOffset, scenePhase == .active, let readLiveCharts else { return }
            while !Task.isCancelled {
                let snapshot = try? await readLiveCharts(offset)
                guard !Task.isCancelled else { return }
                if let snapshot {
                    detail = (offset, snapshot)
                    failedOffset = nil
                    if offset != 0 { return }
                } else {
                    failedOffset = offset
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private var heading: some View {
        Text("Zeitverlauf").font(.headline).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var chartControls: some View {
        Picker("Diagramm im Zeitverlauf", selection: $diagram) {
            Text("Paketabrufe").tag(Diagram.requests)
            Text("Laufende Downloads").tag(Diagram.downloads)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        if readLiveCharts != nil {
            Picker("Zeitraum des Diagramms", selection: $chartOffset) {
                Text("Gewählter Zeitraum").tag(nil as Int?)
                Divider()
                Text("Letzte 5 Min.").tag(Optional(0))
                ForEach(Array(stride(from: 5, through: 55, by: 5)), id: \.self) { minutes in
                    Text("Vor \(minutes)–\(minutes + 5) Min.").tag(Optional(minutes * 60))
                }
            }
            .pickerStyle(.menu).labelsHidden().fixedSize()
            .help("Sekundenansicht für beide Diagramme")
        }
    }

    @ViewBuilder private var series: some View {
        switch diagram {
            case .requests:
                Text(showsLive ? "Anzahl pro Sekunde" : requestIntervalMinutes == 1_440
                     ? "Anzahl pro Tag" : "Anzahl pro \(requestIntervalMinutes) Min.")
                    .font(.caption).foregroundStyle(.secondary)
                demandChart
                HStack(spacing: 16) {
                    ForEach(RequestSeries.allCases) { series in
                        Label(series.rawValue, systemImage: series.symbol).foregroundStyle(series.color)
                    }
                }
                .font(.caption)
                ChartIntervalReadout(text: requestReadout, pinned: selection.pinned != nil)
            case .downloads:
                if let activity = chartActivity, !activity.points.isEmpty {
                    DownloadHistoryChart(activity: activity, timeDomain: timeDomain,
                                         usesDateLabels: chartInterval.duration > 86_400, selection: $selection)
                } else {
                    ContentUnavailableView("Noch kein Download-Verlauf", systemImage: "chart.xyaxis.line",
                                           description: Text("Für den gewählten Zeitraum sind keine Messwerte verfügbar."))
                        .frame(maxWidth: .infinity, minHeight: 208)
                }
        }
    }

    private var nearestReadout: DemandInterval? {
        guard let time = selection.time else { return nil }
        return chartDemand.first { $0.time == time }
    }

    private var requestReadout: String? {
        nearestReadout.map { point in
            let stamp = point.time.formatted(showsLive ? .observabilityDateTime.second() : .observabilityDateTime)
            return "\(stamp) · \(point.requests.formatted()) Paketabrufe · \(point.cacheHits.formatted()) Treffer · \(point.downloads.formatted()) JCDS-Downloads · \(point.sharedRequests.formatted()) geteilt"
        }
    }

    private var demandChart: some View {
        let demand = chartDemand
        let peak = demand.reduce(0) { max($0, $1.requests, $1.cacheHits, $1.downloads) }
        return Chart {
            ForEach(RequestSeries.allCases) { series in
                ForEach(demand) { point in
                    requestMark(series, point: point, at: point.time)
                }
                if let latest = demand.last, latest.time < chartInterval.end {
                    requestMark(series, point: latest, at: chartInterval.end)
                        .accessibilityHidden(true)
                }
            }
            if let nearestReadout {
                RuleMark(x: .value("Auswahl", nearestReadout.time)).foregroundStyle(.secondary).accessibilityHidden(true)
                ForEach(RequestSeries.allCases) { series in
                    PointMark(x: .value("Intervall", nearestReadout.time), y: .value("Anzahl", series.count(nearestReadout)))
                        .foregroundStyle(series.color)
                        .accessibilityHidden(true)
                }
            }
        }
        .chartTimelineAxes(timeDomain: timeDomain, usesDateLabels: chartInterval.duration > 86_400, peak: peak)
        .modifier(ChartIntervalInteraction(selection: $selection, times: demand.map(\.time),
                                           bucketDuration: Double(requestIntervalSeconds), readout: requestReadout))
        .frame(height: 208)
        .accessibilityLabel("Paketabrufe, Cache-Treffer und JCDS-Downloads im Zeitverlauf")
    }

    private func requestMark(_ series: RequestSeries, point: DemandInterval, at time: Date) -> some ChartContent {
        LineMark(x: .value("Intervall", time), y: .value("Anzahl", series.count(point)),
                 series: .value("Serie", series.rawValue))
            .interpolationMethod(.stepEnd)
            .lineStyle(series.stroke)
            .foregroundStyle(series.color)
            .accessibilityLabel(series.rawValue)
    }
}

private extension View {
    func chartTimelineAxes(timeDomain: ClosedRange<Date>, usesDateLabels: Bool, peak: Int) -> some View {
        let step = peak <= 6 ? 1 : max(5, ((peak + 24) / 25) * 5)
        let maximum = max(step * 2, (peak + step - 1) / step * step)
        return chartXScale(domain: timeDomain, range: .plotDimension(endPadding: 24))
            .chartYScale(domain: 0...maximum)
            .chartXAxis {
                AxisMarks(position: .bottom, values: .automatic(desiredCount: 5)) { _ in
                    AxisGridLine()
                    if usesDateLabels {
                        AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                    } else {
                        AxisValueLabel(format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: Array(stride(from: 0, through: maximum, by: step)))
            }
    }

}

struct ChartIntervalSelection {
    var hovered: Date?
    var pinned: Date?
    var time: Date? { pinned ?? hovered }
}

struct ChartIntervalReadout: View {
    let text: String?
    let pinned: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if pinned && text != nil {
                Image(systemName: "pin.fill").font(.caption).accessibilityHidden(true)
            }
            Text(text ?? "Intervallwerte mit Maus oder Pfeiltasten anzeigen.")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pinned && text != nil ? "Fixiert. " + (text ?? "") :
                            text ?? "Intervallwerte mit Maus oder Pfeiltasten anzeigen.")
    }
}

struct ChartIntervalInteraction: ViewModifier {
    @Binding var selection: ChartIntervalSelection
    let times: [Date]
    var bucketDuration: TimeInterval?
    let readout: String?
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Color.clear
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                selection.hovered = timestamp(at: location, proxy: proxy, geometry: geometry)
                            case .ended:
                                selection.hovered = nil
                            }
                        }
                        .gesture(SpatialTapGesture().onEnded { event in
                            guard let time = timestamp(at: event.location, proxy: proxy, geometry: geometry) else { return }
                            focused = true
                            selection.pinned = selection.pinned == time ? nil : time
                        })
                }
                .accessibilityHidden(true)
            }
            .focusable(!times.isEmpty)
            .focused($focused)
            .onKeyPress(.leftArrow) { move(by: -1) }
            .onKeyPress(.rightArrow) { move(by: 1) }
            .onKeyPress(.escape) {
                guard selection.pinned != nil else { return .ignored }
                selection = ChartIntervalSelection()
                return .handled
            }
            .onChange(of: times) {
                if let pinned = selection.pinned, !times.contains(pinned) { selection.pinned = nil }
                if let hovered = selection.hovered, !times.contains(hovered) { selection.hovered = nil }
            }
            .accessibilityHint("Mit Links und Rechts ein Intervall fixieren. Escape löst die Auswahl.")
            .accessibilityValue(readout ?? "Kein Intervall ausgewählt")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: _ = move(by: 1)
                case .decrement: _ = move(by: -1)
                @unknown default: break
                }
            }
    }

    private func timestamp(at point: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) -> Date? {
        guard let anchor = proxy.plotFrame, geometry[anchor].contains(point),
              let time: Date = proxy.value(atX: point.x - geometry[anchor].minX) else { return nil }
        if let bucketDuration {
            guard let start = times.last(where: { $0 <= time }), time.timeIntervalSince(start) < bucketDuration else { return nil }
            return start
        }
        return times.min { abs($0.timeIntervalSince(time)) < abs($1.timeIntervalSince(time)) }
    }

    private func move(by offset: Int) -> KeyPress.Result {
        guard !times.isEmpty else { return .ignored }
        if let time = selection.time, let index = times.firstIndex(of: time) {
            selection.pinned = times[min(max(index + offset, 0), times.count - 1)]
        } else {
            selection.pinned = offset < 0 ? times.last : times.first
        }
        return .handled
    }
}

private struct DownloadHistoryChart: View {
    private enum Source: String {
        case clients = "An Clients"
        case jcds = "Von JCDS"

        var color: Color { self == .clients ? .blue : .orange }
        var symbol: String { self == .clients ? "minus" : "ellipsis" }

        func value(for point: DownloadActivityInterval) -> Int? {
            self == .clients ? point.clients : point.jcds
        }
    }

    private struct Segment: Identifiable {
        let id: Date
        var values: [Measurement]
    }

    private struct Measurement: Identifiable {
        let id: Date
        let count: Int
    }

    let activity: DownloadActivityHistory
    let timeDomain: ClosedRange<Date>
    let usesDateLabels: Bool
    @Binding var selection: ChartIntervalSelection

    private var intervalSeconds: TimeInterval { Double(activity.intervalSeconds) }
    private var showsSeconds: Bool { activity.intervalSeconds == 1 }

    private var selectedPoint: DownloadActivityInterval? {
        guard let time = selection.time else { return nil }
        return activity.points.first { $0.start == time }
    }

    private var readout: String? {
        selectedPoint.map { point in
            let jcds = point.jcds?.formatted() ?? "—"
            let clients = point.clients?.formatted() ?? "—"
            let stamp = point.start.formatted(showsSeconds ? .observabilityDateTime.second() : .observabilityDateTime)
            return "\(stamp) · An Clients \(clients) · Von JCDS \(jcds)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(showsSeconds ? "Spitze pro Sekunde" : activity.intervalMinutes == 1_440 ? "Gemessene Spitze je Serie und Tag" :
                    "Gemessene Spitze je Serie · Intervall \(activity.intervalMinutes) Min.")
                .font(.caption).foregroundStyle(.secondary)
            chart
            HStack(spacing: 16) {
                legend(.clients)
                legend(.jcds)
            }
            .font(.caption)
            ChartIntervalReadout(text: readout, pinned: selection.pinned != nil)
        }
    }

    private var chart: some View {
        let selected = selectedPoint
        let peak = activity.points.reduce(0) { max($0, $1.clients ?? 0, $1.jcds ?? 0) }
        return Chart {
            marks(for: .clients)
            marks(for: .jcds)
            if let selected {
                RuleMark(x: .value("Auswahl", selected.start))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                if let clients = selected.clients {
                    PointMark(x: .value("Intervall", selected.start), y: .value("Gleichzeitige Downloads", clients))
                        .foregroundStyle(Source.clients.color)
                        .accessibilityHidden(true)
                }
                if let jcds = selected.jcds {
                    PointMark(x: .value("Intervall", selected.start), y: .value("Gleichzeitige Downloads", jcds))
                        .foregroundStyle(Source.jcds.color)
                        .accessibilityHidden(true)
                }
            }
        }
        .chartTimelineAxes(timeDomain: timeDomain, usesDateLabels: usesDateLabels, peak: peak)
        .modifier(ChartIntervalInteraction(selection: $selection, times: activity.points.map(\.start),
                                           bucketDuration: intervalSeconds, readout: readout))
        .frame(height: 208)
        .accessibilityLabel("Gleichzeitige Paketübertragungen an Clients und Downloads von JCDS")
    }

    @ChartContentBuilder private func marks(for source: Source) -> some ChartContent {
        ForEach(segments(for: source)) { segment in
            ForEach(segment.values) { value in
                if segment.values.count == 1 {
                    PointMark(x: .value("Intervall", value.id), y: .value("Gleichzeitige Downloads", value.count))
                        .foregroundStyle(source.color)
                        .accessibilityLabel(source.rawValue)
                } else {
                    LineMark(x: .value("Intervall", value.id), y: .value("Gleichzeitige Downloads", value.count),
                             series: .value("Serie", "\(source.rawValue) \(segment.id.timeIntervalSince1970)"))
                        .interpolationMethod(showsSeconds ? .stepEnd : .linear)
                        .foregroundStyle(source.color)
                        .lineStyle(StrokeStyle(lineWidth: 2, dash: source == .jcds ? [6, 3] : []))
                        .accessibilityLabel(source.rawValue)
                }
            }
        }
    }

    private func segments(for source: Source) -> [Segment] {
        var result: [Segment] = []
        for point in activity.points {
            guard let count = source.value(for: point) else { continue }
            let sample = Measurement(id: point.start, count: count)
            if let previous = result.last?.values.last,
               sample.id.timeIntervalSince(previous.id) == intervalSeconds {
                result[result.count - 1].values.append(sample)
            } else {
                result.append(Segment(id: sample.id, values: [sample]))
            }
        }
        if showsSeconds {
            for index in result.indices {
                if let last = result[index].values.last {
                    let end = last.id.addingTimeInterval(intervalSeconds)
                    result[index].values.append(Measurement(id: end, count: last.count))
                }
            }
        }
        return result
    }

    private func legend(_ source: Source) -> some View {
        Label(source.rawValue, systemImage: source.symbol).foregroundStyle(source.color)
    }
}

private struct LiveDownloadSummary: View {
    let clients: Int?
    let jcds: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Laufende Downloads").font(.headline).accessibilityAddTraits(.isHeader)
            HStack(alignment: .top, spacing: 14) {
                SummaryValue(title: "An Clients", value: clients?.formatted() ?? "—", detail: "Paketübertragungen")
                SummaryValue(title: "Von JCDS", value: jcds?.formatted() ?? "—", detail: "Abrufe vom Ursprung")
            }
        }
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
                Link("Cache-Druck in der Dokumentation",
                     destination: URL(string: "https://fabianhartmann2.github.io/JCDS-ContentCache/operate/monitoring/#cache-pressure")!)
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
    let model: LiveMeasurements
    let latest: MetricSample?
    let range: ObservationRange
    let freshness: DataFreshness
    @Binding var group: Group
    @Binding var cachedOnly: Bool
    @State private var viewportHeight: CGFloat = 0

    private var networkChartHeight: CGFloat {
        min(600, 185 + max(0, viewportHeight - 500) * 0.75)
    }

    var body: some View {
        if group == .packages {
            VStack(alignment: .leading, spacing: 17) {
                heading
                PackageTelemetry(snapshot: snapshot, team: model.team, cachedOnly: $cachedOnly) {
                    await model.refreshObservations(range)
                }
            }
            .monitorPadding()
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    heading
                    if group == .network {
                        NetworkTelemetry(snapshot: snapshot, chartHeight: networkChartHeight)
                    } else if let latest {
                        let hours = Int((snapshot.interval.duration / 3_600).rounded())
                        MeasurementsPanel(model: model, sample: latest, range: TimeRange(hours: hours))
                    } else {
                        Text("Für Fills und Speicher liegt noch kein Dienststatus vor.").foregroundStyle(.secondary)
                    }
                }
                .monitorPadding()
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
        }
    }

    @ViewBuilder private var heading: some View {
        MonitorHeading(title: "Cache-Messwerte", state: model.state, freshness: freshness)
        Picker("Messwertgruppe", selection: $group) {
            ForEach(Group.allCases) { choice in Text(choice.rawValue).tag(choice) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }
}

private struct NetworkTelemetry: View {
    let snapshot: ObservationSnapshot
    let chartHeight: CGFloat
    @State private var interfaceID = "en0"
    @State private var selection = ChartIntervalSelection()

    var body: some View {
        let link = snapshot.links.first { $0.id == interfaceID } ?? snapshot.links.first
        let samples = snapshot.linkSamples[link?.id ?? "", default: []]
        let incidents = snapshot.incidents.filter { $0.interface == link?.id }
        HStack {
            Text("Netzwerkauslastung").font(.headline).accessibilityAddTraits(.isHeader)
            Spacer()
            Picker("Netzwerkschnittstelle", selection: Binding(get: { link?.id ?? "" }, set: { interfaceID = $0 })) {
                ForEach(snapshot.links) { link in Text(link.name).tag(link.id) }
            }.labelsHidden().fixedSize()
        }
        if let capacity = link?.megabitsPerSecond {
            let samplePeak = samples.compactMap(\.utilization).max() ?? 0
            let incidentPeak = incidents.map { $0.peak / $0.capacity }.max() ?? 0
            let percent = max(samplePeak, incidentPeak)
            HStack(alignment: .top, spacing: 20) {
                SummaryValue(title: "Ausgehandelter Link", value: capacity.formatted() + " Mbit/s", detail: "Je Richtung")
                SummaryValue(title: "Spitze", value: percent.formatted(.percent.precision(.fractionLength(0))), detail: "Empfang oder Versand")
                SummaryValue(title: "Hohe Auslastung", value: incidents.count.formatted(), detail: "Ereignisse im Zeitraum")
            }
        } else if link != nil {
            Label("Linkrate unbekannt. Die Durchsatzmessung bleibt verfügbar.", systemImage: "info.circle")
                .foregroundStyle(.secondary)
        }
        if samples.isEmpty {
            Text("Für diesen Zeitraum liegen keine Netzwerkmessungen vor.").foregroundStyle(.secondary)
        } else {
            networkChart(samples: samples, capacity: link?.megabitsPerSecond)
        }
        HStack(spacing: 15) {
            Label("Empfang", systemImage: "minus").foregroundStyle(.blue)
            Label("Versand", systemImage: "ellipsis").foregroundStyle(.orange)
            if link?.megabitsPerSecond != nil {
                Label("Schwelle \(70) %", systemImage: "line.horizontal.3")
                    .foregroundStyle(.secondary)
            }
        }.font(.caption)
        if !samples.isEmpty {
            ChartIntervalReadout(text: readout(for: selectedSample(in: samples)), pinned: selection.pinned != nil)
        }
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

    private func selectedSample(in samples: [LinkSample]) -> LinkSample? {
        guard let time = selection.time else { return nil }
        return samples.first { $0.time == time }
    }

    private func readout(for sample: LinkSample?) -> String? {
        sample.map {
            let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
            return "\($0.time.formatted(.observabilityDateTime)) · Empfang \($0.receive.formatted(format)) Mbit/s · Versand \($0.send.formatted(format)) Mbit/s"
        }
    }

    private func networkChart(samples: [LinkSample], capacity: Double?) -> some View {
        let selected = selectedSample(in: samples)
        return Chart {
            ForEach(samples) { sample in
                LineMark(x: .value("Zeit", sample.time), y: .value("Mbit/s", sample.receive),
                         series: .value("Richtung", "Empfang"))
                    .foregroundStyle(Color.blue)
                LineMark(x: .value("Zeit", sample.time), y: .value("Mbit/s", sample.send),
                         series: .value("Richtung", "Versand"))
                    .foregroundStyle(Color.orange).lineStyle(StrokeStyle(lineWidth: 2, dash: [6, 3]))
            }
            if let selected {
                RuleMark(x: .value("Auswahl", selected.time)).foregroundStyle(.secondary).accessibilityHidden(true)
                PointMark(x: .value("Zeit", selected.time), y: .value("Empfang", selected.receive))
                    .foregroundStyle(.blue).accessibilityHidden(true)
                PointMark(x: .value("Zeit", selected.time), y: .value("Versand", selected.send))
                    .foregroundStyle(.orange).accessibilityHidden(true)
            }
            if let capacity {
                RuleMark(y: .value("Schwelle", capacity * Double(70) / 100))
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
        .modifier(ChartIntervalInteraction(selection: $selection, times: samples.map(\.time),
                                           readout: readout(for: selected)))
        .onChange(of: interfaceID) { selection = ChartIntervalSelection() }
        .frame(height: chartHeight)
        .accessibilityLabel("Empfang und Versand in Megabit pro Sekunde")
    }
}

private struct PackageTelemetry: View {
    let snapshot: ObservationSnapshot
    let team: String
    @Binding var cachedOnly: Bool
    let didRemove: () async -> Void

    @State private var query = ""
    @State private var selection: PackageDemand?
    @State private var sortOrder = [KeyPathComparator(\PackageDemand.requests, order: .reverse),
                                    KeyPathComparator(\PackageDemand.name)]

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(alignment: .top, spacing: 20) {
                SummaryValue(title: "Pakete im Cache", value: snapshot.cachedPackages.formatted(), detail: "Aktueller Bestand")
                SummaryValue(title: "Cache-Grösse",
                             value: snapshot.cachedPackageBytes?.formatted(.byteCount(style: .file)) ?? "—",
                             detail: "Gesamtgrösse der gespeicherten Pakete")
                SummaryValue(title: "Paketabrufe", value: snapshot.requests.formatted(), detail: "Im gewählten Zeitraum")
            }
            Divider()
            HStack {
                Text("Abrufe pro Paket").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Toggle("Nur Pakete im Cache", isOn: $cachedOnly)
                TextField("Paket suchen", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
            }
            let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let packages = snapshot.packages.filter { !cachedOnly || $0.cached }
            let rows = packages.filter { search.isEmpty || $0.name.localizedStandardContains(search) }
            if rows.isEmpty {
                Group {
                    if packages.isEmpty && snapshot.cachedPackages == 0 {
                        ContentUnavailableView("Cache ist leer", systemImage: "shippingbox",
                                               description: Text("Abgerufene Pakete erscheinen nach dem Speichern im Cache."))
                    } else if packages.isEmpty {
                        ContentUnavailableView("Keine Pakete für diesen Zeitraum", systemImage: "shippingbox")
                    } else {
                        ContentUnavailableView.search(text: search)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 135, maxHeight: .infinity)
            } else {
                Table(rows.sorted(using: sortOrder), sortOrder: $sortOrder) {
                    TableColumn("Paket", value: \.name) { row in
                        Button { selection = row } label: {
                            Text(row.name).lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.link)
                        .help(row.name)
                    }
                    TableColumn("Abrufe", value: \.requests) { row in Text(row.requests.formatted()).monospacedDigit() }
                        .width(min: 56, ideal: 74, max: 88)
                    TableColumn("Grösse") { row in
                        Text(row.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
                    }
                    .width(min: 72, ideal: 90, max: 104)
                    TableColumn("Im Cache") { row in
                        Label(row.cached ? "Ja" : "Nein",
                              systemImage: row.cached ? "checkmark.circle" : "minus.circle")
                    }.width(min: 64, ideal: 80, max: 96)
                }
                .frame(minHeight: 135, maxHeight: .infinity)
            }
        }
        .sheet(item: $selection) { row in
            CachedPackageSheet(row: row, team: team, didRemove: didRemove)
        }
    }
}

private struct CachedPackageSheet: View {
    private enum State {
        case loading, current(CachedPackageDetails?), unavailable, removed

        var title: LocalizedStringKey {
            switch self {
            case .loading: "Cache wird geprüft …"
            case .current(.some): "Im Cache"
            case .current(nil): "Nicht im Cache"
            case .unavailable: "Cache-Status nicht verfügbar"
            case .removed: "Aus Cache entfernt"
            }
        }

        var symbol: String {
            switch self {
            case .loading: "clock"
            case .current(.some): "checkmark.circle.fill"
            case .current(nil), .removed: "archivebox"
            case .unavailable: "exclamationmark.triangle"
            }
        }
    }

    let row: PackageDemand
    let team: String
    let didRemove: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var state = State.loading
    @State private var confirming = false
    @State private var removing = false
    @State private var removalError: String?

    private var details: CachedPackageDetails? {
        guard case .current(let details) = state else { return nil }
        return details
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(row.name).font(.title2.weight(.semibold)).textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                Label(state.title, systemImage: state.symbol)
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            Form {
                Section("Paket") {
                    if let size = details?.sizeBytes ?? row.bytes {
                        LabeledContent("Dateigrösse") {
                            Text(size, format: .byteCount(style: .file, includesActualByteCount: true))
                        }
                    }
                    LabeledContent("Abrufe im Zeitraum", value: row.requests.formatted())
                    LabeledContent("Quelle", value: "JCDS")
                }
                if let details {
                    CachedPackageMetadata(details: details)
                } else if case .unavailable = state {
                    Button("Cache-Status erneut laden") { Task { await loadDetails() } }
                }
            }
            .formStyle(.grouped)
            Divider()
            if let removalError {
                Label(removalError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
            }
            HStack {
                Button("Aus Cache entfernen …", role: .destructive) { confirming = true }
                    .disabled(details == nil || removing)
                if removing { ProgressView().controlSize(.small).accessibilityLabel("Paket wird entfernt") }
                Spacer()
                Button("Fertig") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
            .disabled(removing)
        }
        .frame(width: 510, height: details != nil ? 530 : 365)
        .interactiveDismissDisabled(removing)
        .task { await loadDetails() }
        .alert("Paket aus Cache entfernen?", isPresented: $confirming, presenting: details) { details in
            Button("Abbrechen", role: .cancel) {}
            Button("Entfernen", role: .destructive) { remove(details.identity) }
        } message: { _ in
            Text("Die lokale Kopie von «\(row.name)» wird entfernt. Beim nächsten Abruf lädt der Cache das Paket erneut von JCDS.")
        }
    }

    private func loadDetails() async {
        state = .loading
        do {
            state = .current(try await StatusClient.readCachedPackage(row.name, team: team))
        } catch {
            state = .unavailable
        }
    }

    private func remove(_ identity: CachedPackageIdentity) {
        removing = true
        removalError = nil
        Task {
            defer { removing = false }
            do {
                try await CachedPackageClient.requestRemoval(identity, team: team)
                state = .removed
                await didRemove()
            } catch CachedPackageError.cancelled {
                return
            } catch CachedPackageError.changed {
                await loadDetails()
                removalError = CachedPackageError.changed.localizedDescription
                await didRemove()
            } catch let error as CachedPackageError {
                removalError = error.localizedDescription
            } catch {
                removalError = CachedPackageError.unavailable.localizedDescription
            }
        }
    }
}

private struct CachedPackageMetadata: View {
    let details: CachedPackageDetails

    var body: some View {
        Section("Cache-Metadaten") {
            if let publishedAt = details.publishedAt {
                LabeledContent("Gespeichert am") { Text(publishedAt, format: .dateTime.day().month().year().hour().minute()) }
            }
            LabeledContent("Letzter Zugriff") {
                Text(details.lastAccessAt, format: .dateTime.day().month().year().hour().minute())
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("SHA3-512")
                    Spacer()
                    Button("Prüfsumme kopieren", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(details.sha3, forType: .string)
                    }
                    .labelStyle(.iconOnly)
                    .help("Vollständige SHA3-512-Prüfsumme kopieren")
                }
                Text(verbatim: details.sha3.prefix(64) + "\n" + details.sha3.dropFirst(64))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text(verbatim: details.sha3))
            }
        }
    }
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
