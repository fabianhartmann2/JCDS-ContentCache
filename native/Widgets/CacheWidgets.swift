import PlatformIPC
import SwiftUI
import WidgetKit

struct CacheWidgetEntry<Choice>: TimelineEntry {
    let date: Date
    let choice: Choice
    let period: CacheWidgetPeriod
    let snapshot: WidgetSnapshot?
    var stale = false

    var freshness: String {
        guard let snapshot else { return "Dienst nicht erreichbar" }
        let time = snapshot.interval.end.formatted(
            Date.FormatStyle(locale: Locale(identifier: "de_CH")).hour().minute()
        )
        return stale ? "Veraltet · \(time)" : "Stand \(time)"
    }
}

private enum WidgetUpdates {
    static func snapshot(for period: CacheWidgetPeriod) async -> WidgetSnapshot? {
        guard let team = Bundle.main.object(forInfoDictionaryKey: "JCDSDeveloperTeam") as? String else { return nil }
        return try? await WidgetSnapshotClient.read(hours: period.rawValue, team: team)
    }

    static func timeline<Choice>(choice: Choice, period: CacheWidgetPeriod) async -> Timeline<CacheWidgetEntry<Choice>> {
        let value = await snapshot(for: period)
        let now = Date.now
        var entries = [CacheWidgetEntry(date: now, choice: choice, period: period, snapshot: value)]
        if let value {
            entries.append(CacheWidgetEntry(date: value.interval.end.addingTimeInterval(45 * 60),
                                            choice: choice, period: period, snapshot: value, stale: true))
        }
        return Timeline(entries: entries, policy: .after(now.addingTimeInterval(20 * 60)))
    }
}

struct MetricProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> CacheWidgetEntry<CacheWidgetMetric> {
        CacheWidgetEntry(date: .now, choice: .served, period: .day, snapshot: WidgetPreviewData.sample(.day))
    }

    func snapshot(for configuration: CacheMetricIntent, in context: Context) async -> CacheWidgetEntry<CacheWidgetMetric> {
        let period = configuration.metric.usesPeriod ? configuration.period : .hour
        let sample = if context.isPreview { WidgetPreviewData.sample(period) }
                     else { await WidgetUpdates.snapshot(for: period) }
        return CacheWidgetEntry(date: .now, choice: configuration.metric, period: period, snapshot: sample)
    }

    func timeline(for configuration: CacheMetricIntent, in context: Context) async -> Timeline<CacheWidgetEntry<CacheWidgetMetric>> {
        await WidgetUpdates.timeline(choice: configuration.metric, period: configuration.metric.usesPeriod ? configuration.period : .hour)
    }
}

struct ChartProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> CacheWidgetEntry<CacheWidgetChart> {
        CacheWidgetEntry(date: .now, choice: .requests, period: .day, snapshot: WidgetPreviewData.sample(.day))
    }

    func snapshot(for configuration: CacheChartIntent, in context: Context) async -> CacheWidgetEntry<CacheWidgetChart> {
        let period = configuration.period
        let sample = if context.isPreview { WidgetPreviewData.sample(period) }
                     else { await WidgetUpdates.snapshot(for: period) }
        return CacheWidgetEntry(date: .now, choice: configuration.chart, period: period, snapshot: sample)
    }

    func timeline(for configuration: CacheChartIntent, in context: Context) async -> Timeline<CacheWidgetEntry<CacheWidgetChart>> {
        await WidgetUpdates.timeline(choice: configuration.chart, period: configuration.period)
    }
}

struct CacheMetricWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "cache.metric", intent: CacheMetricIntent.self, provider: MetricProvider()) { entry in
            CacheMetricWidgetView(entry: entry)
                .containerBackground(for: .widget) { CacheWidgetBackground() }
        }
        .configurationDisplayName("Cache-Messwert")
        .description("Zeigt einen ausgewählten Messwert von JCDS Asset Cache.")
        .supportedFamilies([.systemSmall])
    }
}

struct CacheChartWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetMetrics.chartKind, intent: CacheChartIntent.self, provider: ChartProvider()) { entry in
            CacheChartWidgetView(entry: entry)
                .containerBackground(for: .widget) { CacheWidgetBackground() }
        }
        .configurationDisplayName("Cache-Diagramm")
        .description("Zeigt Paketabrufe, laufende Downloads, Netzwerkauslastung oder Quellnetze.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

@main
struct JCDSWidgetBundle: WidgetBundle {
    var body: some Widget {
        CacheMetricWidget()
        CacheChartWidget()
    }
}
