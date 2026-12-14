import Charts
import PlatformIPC
import SwiftUI
import WidgetKit

struct CacheChartWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: CacheWidgetEntry<CacheWidgetChart>

    private var chart: CacheWidgetChart { entry.choice }
    private var expanded: Bool { family == .systemLarge }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if let snapshot = entry.snapshot {
                let series = WidgetChartSeries.forChart(chart, snapshot: snapshot)
                if chart == .subnets && !snapshot.subnets.isEmpty {
                    subnetBars(snapshot.subnets)
                    if expanded { expandedFacts(snapshot) }
                } else if series.contains(where: { !$0.segments.isEmpty }) {
                    plot(snapshot, series: series)
                    legend(series, threshold: networkThreshold(snapshot))
                    if expanded { expandedFacts(snapshot) }
                } else {
                    empty("Keine Messwerte", symbol: "chart.xyaxis.line")
                }
            } else {
                empty("Dienst nicht erreichbar", symbol: "exclamationmark.circle")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 7) {
            CacheWidgetGlyph(symbol: chart.icon)
            VStack(alignment: .leading, spacing: 1) {
                Text(chart.rawValue).font(.caption.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.8)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            Spacer(minLength: 4)
            if entry.snapshot != nil {
                WidgetFreshnessLabel(text: entry.freshness, stale: entry.stale)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        let range = entry.period.shortLabel
        guard let snapshot = entry.snapshot else { return range }
        return switch chart {
        case .requests: "Anzahl pro \(snapshot.demandIntervalMinutes) Min. · \(range)"
        case .downloads: "Spitze je \(snapshot.downloadActivity.intervalMinutes) Min. · \(range)"
        case .network: [snapshot.link?.name, range].compactMap { $0 }.joined(separator: " · ")
        case .subnets: "Anzahl pro Quellnetz · \(range)"
        }
    }

    private func plot(_ snapshot: WidgetSnapshot, series: [WidgetChartSeries]) -> some View {
        let interval = snapshot.interval
        let start = min(interval.start, series.compactMap { $0.segments.first?.first?.time }.min() ?? interval.start)
        let ticks = [interval.start, interval.start.addingTimeInterval(interval.duration / 2), interval.end]
        let threshold = networkThreshold(snapshot)
        let maximum = yMaximum(series, percent: threshold != nil)
        let dateStyle = Date.FormatStyle(locale: Locale(identifier: "de_CH")).hour().minute()
        return Chart {
            if let threshold {
                RuleMark(y: .value("Schwelle", threshold))
                    .foregroundStyle(WidgetChartSeries.thresholdColor)
                    .lineStyle(WidgetChartSeries.thresholdStroke)
            }
            ForEach(series) { series in
                ForEach(Array(series.segments.enumerated()), id: \.offset) { segment in
                    ForEach(segment.element) { point in
                        if segment.element.count == 1 {
                            PointMark(x: .value("Zeit", point.time), y: .value(series.title, point.value))
                                .foregroundStyle(series.color)
                        } else {
                            LineMark(x: .value("Zeit", point.time), y: .value(series.title, point.value),
                                     series: .value("Reihe", "\(series.title) \(segment.offset)"))
                                .foregroundStyle(series.color)
                                .lineStyle(series.stroke)
                                .interpolationMethod(chart == .requests ? .stepEnd : .linear)
                        }
                    }
                }
            }
        }
        .chartXScale(domain: start...interval.end)
        .chartYScale(domain: 0...maximum)
        .chartXAxis {
            AxisMarks(values: ticks) { mark in
                let anchor: UnitPoint = mark.index == 0 ? .topLeading : mark.index == 2 ? .topTrailing : .top
                AxisValueLabel(anchor: anchor, collisionResolution: .disabled) {
                    if let date = mark.as(Date.self) {
                        let previousDay = mark.index == 0 && !Calendar.current.isDate(date, inSameDayAs: interval.end)
                        Text((previousDay ? "Gestern " : "") + date.formatted(dateStyle))
                            .font(.system(size: 9)).monospacedDigit()
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, maximum / 2, maximum]) { mark in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6)).foregroundStyle(.secondary.opacity(0.4))
                AxisValueLabel {
                    if let value = mark.as(Double.self) {
                        Text(value.formatted(.number.precision(.fractionLength(0))) + (threshold == nil ? "" : "%"))
                            .font(.system(size: 9)).monospacedDigit()
                    }
                }
            }
        }
        .padding(.horizontal, 3)
        .padding(.top, 3)
        .frame(maxHeight: .infinity)
        .accessibilityLabel(chart.rawValue)
        .accessibilityValue(plotSummary(snapshot, series: series))
    }

    private func yMaximum(_ series: [WidgetChartSeries], percent: Bool) -> Double {
        let peak = series.flatMap { $0.segments.joined().map(\.value) }.max() ?? 0
        if percent { return max(100, ceil(peak / 20) * 20) }
        let step = max(2, ceil(peak / 10) * 2)
        return max(step, ceil(peak / step) * step)
    }

    private func networkThreshold(_ snapshot: WidgetSnapshot) -> Double? {
        guard chart == .network, let rate = snapshot.link?.megabitsPerSecond, rate > 0 else { return nil }
        return 70
    }

    private func legend(_ series: [WidgetChartSeries], threshold: Double?) -> some View {
        HStack(spacing: 7) {
            ForEach(series) { row in
                legendItem(row.title, color: row.color, stroke: row.stroke)
            }
            if threshold != nil {
                legendItem("Schwelle 70 %", color: WidgetChartSeries.thresholdColor, stroke: WidgetChartSeries.thresholdStroke)
            } else if chart == .network {
                Text("Mbit/s").font(.system(size: 9))
            }
        }
        .foregroundStyle(.secondary)
    }

    private func legendItem(_ title: String, color: Color, stroke: StrokeStyle) -> some View {
        HStack(spacing: 4) {
            WidgetLegendLine(color: color, stroke: stroke).frame(width: 13, height: 7)
            Text(title).font(.system(size: 10, weight: .medium))
                .lineLimit(1).minimumScaleFactor(0.75)
        }
    }

    private func subnetBars(_ values: [SubnetDemand]) -> some View {
        let peak = Double(values.first?.requests ?? 0)
        return VStack(spacing: expanded ? 13 : 5) {
            ForEach(values) { row in
                HStack(spacing: 7) {
                    Text(row.prefix)
                        .font(.system(size: expanded ? 11 : 9, design: .monospaced))
                        .lineLimit(1).minimumScaleFactor(0.65)
                        .frame(width: expanded ? 124 : 113, alignment: .leading)
                    GeometryReader { proxy in
                        Capsule().fill(Color.accentColor.opacity(0.14))
                        Capsule().fill(Color.accentColor)
                            .frame(width: peak > 0 ? proxy.size.width * Double(row.requests) / peak : 0)
                    }
                    .frame(height: expanded ? 8 : 5)
                    .accessibilityHidden(true)
                    Text(row.requests.formatted()).font(.system(size: expanded ? 11 : 10, weight: .semibold))
                        .monospacedDigit()
                        .frame(minWidth: 32, alignment: .trailing)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.prefix)
                .accessibilityValue("\(row.requests.formatted()) Paketabrufe")
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func facts(_ snapshot: WidgetSnapshot) -> [(title: String, value: String)] {
        switch chart {
        case .requests: return [
            ("Paketabrufe", snapshot.requests.formatted()),
            ("Cache-Treffer", snapshot.cacheHits.formatted()),
            ("JCDS-Downloads", snapshot.jcdsDownloads.formatted())
        ]
        case .downloads: return [
            ("An Clients · zuletzt", snapshot.activeClients?.formatted() ?? "—"),
            ("Von JCDS · zuletzt", snapshot.activeJCDS?.formatted() ?? "—")
        ]
        case .network:
            return WidgetChartSeries.forChart(chart, snapshot: snapshot).map {
                let peak = $0.segments.joined().map(\.value).max()
                let unit = networkThreshold(snapshot) == nil ? " Mbit/s" : " %"
                let value = peak?.formatted(.number.precision(.fractionLength(0))).appending(unit)
                return ("Spitze " + $0.title, value ?? "—")
            }
        case .subnets:
            let share = snapshot.subnets.first.flatMap { leading in
                snapshot.requests > 0 ? (Double(leading.requests) / Double(snapshot.requests))
                    .formatted(.percent.precision(.fractionLength(0))) : nil
            }
            return [("Paketabrufe", snapshot.requests.formatted()), ("Grösstes Quellnetz", share ?? "—")]
        }
    }

    private func plotSummary(_ snapshot: WidgetSnapshot, series: [WidgetChartSeries]) -> String {
        let peaks = chart == .downloads ? series.compactMap { item in
            item.segments.joined().map(\.value).max().map { "Spitze \(item.title) \(Int($0).formatted())" }
        } : []
        return (facts(snapshot).map { "\($0.title) \($0.value)" } + peaks).joined(separator: ", ")
    }

    private func expandedFacts(_ snapshot: WidgetSnapshot) -> some View {
        VStack(spacing: 6) {
            Divider()
            HStack(alignment: .top, spacing: 8) {
                ForEach(facts(snapshot), id: \.title) { fact in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(fact.value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                        Text(fact.title).font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func empty(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct WidgetLegendLine: View {
    let color: Color
    let stroke: StrokeStyle

    var body: some View {
        GeometryReader { proxy in
            Path {
                $0.move(to: CGPoint(x: 0, y: proxy.size.height / 2))
                $0.addLine(to: CGPoint(x: proxy.size.width, y: proxy.size.height / 2))
            }
            .stroke(color, style: stroke)
        }
        .accessibilityHidden(true)
    }
}
