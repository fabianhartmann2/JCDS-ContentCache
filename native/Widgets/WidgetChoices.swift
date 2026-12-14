import AppIntents
import Foundation
import PlatformIPC

enum CacheWidgetPeriod: Int, AppEnum {
    case hour = 1
    case day = 24

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Zeitraum")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .hour: "1 Std.",
        .day: "24 Std."
    ]

    var label: String { self == .hour ? "Letzte Stunde" : "Letzte 24 Std." }
    var shortLabel: String { self == .hour ? "1 Std." : "24 Std." }
}

enum CacheWidgetMetric: String, AppEnum {
    case served = "Ausgelieferte Daten"
    case hitRate = "Trefferquote"
    case pressure = "Cache-Druck"
    case packages = "Pakete im Cache"
    case requests = "Paketabrufe"
    case cacheSize = "Cache-Grösse"
    case activeClients = "Downloads an Clients"

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Messwert")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .served: "Ausgelieferte Daten",
        .hitRate: "Trefferquote",
        .pressure: "Cache-Druck",
        .packages: "Pakete im Cache",
        .requests: "Paketabrufe",
        .cacheSize: "Cache-Grösse",
        .activeClients: "Downloads an Clients"
    ]

    var icon: String {
        switch self {
        case .served: "arrow.up.right"
        case .hitRate: "checkmark.circle"
        case .pressure: "gauge.with.dots.needle.33percent"
        case .packages: "shippingbox"
        case .requests: "tray.and.arrow.down"
        case .cacheSize: "internaldrive"
        case .activeClients: "arrow.down.circle"
        }
    }

    var context: String {
        switch self {
        case .served: "An Clients"
        case .hitRate: "Anteil aus dem Cache"
        case .pressure: "Maximum"
        case .packages: "Lokal gespeichert"
        case .requests: "Alle Quellen"
        case .cacheSize: "Gespeicherte Pakete"
        case .activeClients: "Beim letzten Messpunkt"
        }
    }

    var usesPeriod: Bool {
        switch self {
        case .packages, .cacheSize, .activeClients: false
        default: true
        }
    }

    func value(_ snapshot: WidgetSnapshot) -> String? {
        switch self {
        case .served: snapshot.dataServed?.formatted(.byteCount(style: .file))
        case .hitRate:
            snapshot.requests > 0 ? (Double(snapshot.cacheHits) / Double(snapshot.requests))
                .formatted(.percent.precision(.fractionLength(0))) : nil
        case .pressure: snapshot.pressure.map { (Double($0) / 100).formatted(.percent) }
        case .packages: snapshot.cachedPackages?.formatted()
        case .requests: snapshot.demand.isEmpty ? nil : snapshot.requests.formatted()
        case .cacheSize: snapshot.cachedBytes?.formatted(.byteCount(style: .file))
        case .activeClients: snapshot.activeClients?.formatted()
        }
    }
}

enum CacheWidgetChart: String, AppEnum {
    case requests = "Paketabrufe"
    case downloads = "Laufende Downloads"
    case network = "Netzwerkauslastung"
    case subnets = "Paketabrufe nach Quellnetz"

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Diagramm")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .requests: "Paketabrufe",
        .downloads: "Laufende Downloads",
        .network: "Netzwerkauslastung",
        .subnets: "Paketabrufe nach Quellnetz"
    ]

    var icon: String {
        switch self {
        case .requests: "chart.xyaxis.line"
        case .downloads: "arrow.down.circle"
        case .network: "network"
        case .subnets: "network.badge.shield.half.filled"
        }
    }
}

struct CacheMetricIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Cache-Messwert"

    @Parameter(title: "Messwert", default: .served)
    var metric: CacheWidgetMetric

    @Parameter(title: "Zeitraum", default: .day)
    var period: CacheWidgetPeriod
}

struct CacheChartIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Cache-Diagramm"

    @Parameter(title: "Diagramm", default: .requests)
    var chart: CacheWidgetChart

    @Parameter(title: "Zeitraum", default: .day)
    var period: CacheWidgetPeriod
}
