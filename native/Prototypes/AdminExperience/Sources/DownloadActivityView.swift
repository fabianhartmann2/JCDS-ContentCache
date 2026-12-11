import Charts
import SwiftUI

struct DownloadActivityView: View {
    let activity: DownloadActivity
    @Binding var selection: Date?

    private var selectedPoint: DownloadActivityInterval? {
        guard let selection else { return nil }
        return activity.points.last { $0.start <= selection }
    }

    private var bounds: (maximum: Int, gridStep: Int) {
        let peak = activity.points.map { max($0.peak.clients, $0.peak.jcds) }.max() ?? 0
        let step = peak <= 6 ? 1 : 5
        return (max(step * 2, (peak + step - 1) / step * step), step)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(activity.intervalMinutes == 1_440 ? "Spitze je Serie und Tag" :
                    "Spitze je Serie · Intervall \(activity.intervalMinutes) Min.")
                .font(.caption).foregroundStyle(.secondary)

            if activity.points.isEmpty {
                Text("Für diesen Zeitraum liegen keine Messpunkte vor.").foregroundStyle(.secondary)
            } else {
                chart
                HStack(spacing: 16) {
                    Label {
                        Text("An Clients")
                    } icon: {
                        Image(systemName: "minus").foregroundStyle(.blue)
                    }
                    Label {
                        Text("Von JCDS")
                    } icon: {
                        Image(systemName: "ellipsis").foregroundStyle(.orange)
                    }
                }
                .font(.caption)
                if let point = selectedPoint {
                    Text("\(point.start, format: .observabilityDateTime) · An Clients \(point.peak.clients) · Von JCDS \(point.peak.jcds)")
                        .font(.callout).monospacedDigit()
                }
            }
        }
    }

    private var chart: some View {
        let selected = selectedPoint
        let bounds = bounds
        return Chart {
            ForEach(activity.points) { point in
                LineMark(x: .value("Intervall", point.start), y: .value("Gleichzeitige Downloads", point.peak.clients),
                         series: .value("Serie", "An Clients"))
                    .foregroundStyle(Color.blue)
                    .accessibilityLabel("An Clients")
                LineMark(x: .value("Intervall", point.start), y: .value("Gleichzeitige Downloads", point.peak.jcds),
                         series: .value("Serie", "Von JCDS"))
                    .foregroundStyle(Color.orange)
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [6, 3]))
                    .accessibilityLabel("Von JCDS")
            }
            if let selected {
                RuleMark(x: .value("Auswahl", selected.start))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                PointMark(x: .value("Intervall", selected.start), y: .value("Gleichzeitige Downloads", selected.peak.clients))
                    .foregroundStyle(Color.blue)
                    .accessibilityHidden(true)
                PointMark(x: .value("Intervall", selected.start), y: .value("Gleichzeitige Downloads", selected.peak.jcds))
                    .foregroundStyle(Color.orange)
                    .accessibilityHidden(true)
            }
        }
        .chartXScale(domain: activity.interval.start...activity.interval.end, range: .plotDimension(endPadding: 24))
        .chartYScale(domain: 0...bounds.maximum)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                AxisGridLine()
                if activity.interval.duration > 86_400 {
                    AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                } else {
                    AxisValueLabel(format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: Array(stride(from: 0, through: bounds.maximum, by: bounds.gridStep)))
        }
        .chartXSelection(value: $selection)
        .frame(height: 208)
        .accessibilityLabel("Gleichzeitige Paketübertragungen an Clients und Downloads von JCDS")
        .accessibilityHint("Wähle einen Zeitpunkt im Diagramm, um die Spitzen für dieses Intervall zu sehen.")
    }
}
