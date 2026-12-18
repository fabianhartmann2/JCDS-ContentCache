import PlatformIPC
import SwiftUI

struct WidgetChartSeries: Identifiable {
    struct Point: Identifiable {
        let time: Date
        let value: Double
        var id: Date { time }
    }

    let title: String
    let color: Color
    let stroke: StrokeStyle
    let segments: [[Point]]
    var id: String { title }

    static let thresholdColor = Color(nsColor: .secondaryLabelColor)
    static let thresholdStroke = StrokeStyle(lineWidth: 1, dash: [2, 3])

    static func forChart(_ chart: CacheWidgetChart, snapshot: WidgetSnapshot) -> [Self] {
        let solid = StrokeStyle(lineWidth: 2)
        let dashed = StrokeStyle(lineWidth: 2, dash: [6, 3])
        switch chart {
        case .requests:
            func points(_ key: KeyPath<DemandInterval, Int>) -> [[Point]] {
                var result = snapshot.demand.map { Point(time: $0.time, value: Double($0[keyPath: key])) }
                if let last = result.last, last.time < snapshot.interval.end {
                    result.append(Point(time: snapshot.interval.end, value: last.value))
                }
                return result.isEmpty ? [] : [result]
            }
            return [
                .init(title: "Paketabrufe", color: .blue, stroke: StrokeStyle(lineWidth: 3), segments: points(\.requests)),
                .init(title: "Cache-Treffer", color: .teal, stroke: StrokeStyle(lineWidth: 1.5, dash: [6, 3]), segments: points(\.cacheHits)),
                .init(title: "JCDS-Downloads", color: .orange, stroke: StrokeStyle(lineWidth: 2, dash: [2, 3]), segments: points(\.downloads))
            ]
        case .downloads:
            let maximumGap = TimeInterval(snapshot.downloadActivity.intervalMinutes * 60)
            return [
                .init(title: "An Clients", color: .blue, stroke: solid, segments: contiguous(
                    snapshot.downloadActivity.points.compactMap { sample in
                        sample.clients.map { Point(time: sample.start, value: Double($0)) }
                    }, maximumGap: maximumGap
                )),
                .init(title: "Von JCDS", color: .orange, stroke: dashed, segments: contiguous(
                    snapshot.downloadActivity.points.compactMap { sample in
                        sample.jcds.map { Point(time: sample.start, value: Double($0)) }
                    }, maximumGap: maximumGap
                ))
            ]
        case .network:
            let scale = snapshot.link?.megabitsPerSecond.flatMap { $0 > 0 ? 100 / $0 : nil } ?? 1
            let hours = snapshot.interval.duration <= 3_600 ? 1 : 24
            let interval = ObservationResolution.networkIntervalSeconds(hours: hours)
            let maximumGap = TimeInterval(interval * 2)
            func points(_ key: KeyPath<LinkSample, Double>) -> [[Point]] {
                contiguous(snapshot.linkSamples.map { Point(time: $0.time, value: $0[keyPath: key] * scale) },
                           maximumGap: maximumGap)
            }
            return [
                .init(title: "Empfang", color: .blue, stroke: solid, segments: points(\.receive)),
                .init(title: "Versand", color: .orange, stroke: dashed, segments: points(\.send))
            ]
        case .subnets:
            return []
        }
    }

    private static func contiguous(_ points: [Point], maximumGap: TimeInterval) -> [[Point]] {
        var segments: [[Point]] = []
        for point in points {
            if let last = segments.last?.last, point.time.timeIntervalSince(last.time) <= maximumGap {
                segments[segments.count - 1].append(point)
            } else {
                segments.append([point])
            }
        }
        return segments
    }
}
