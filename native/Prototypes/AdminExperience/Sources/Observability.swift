import Foundation

enum ObservationRange: String, CaseIterable, Identifiable {
    case hour = "1 Std."
    case sixHours = "6 Std."
    case day = "24 Std."
    case week = "7 Tage"
    case retained = "Gesamt"

    var id: Self { self }

    func interval(ending end: Date, retention: Int) -> DateInterval {
        let requested: Int
        switch self {
        case .hour: requested = 3_600
        case .sixHours: requested = 21_600
        case .day: requested = 86_400
        case .week: requested = 604_800
        case .retained: requested = retention * 86_400
        }
        return DateInterval(start: end.addingTimeInterval(-Double(min(requested, retention * 86_400))), end: end)
    }

    var legacy: TimeRange {
        switch self {
        case .hour: .hour
        case .sixHours: .sixHours
        default: .day
        }
    }
}

enum PackageOrigin: String, Sendable {
    case local = "Cache", jcds = "JCDS", shared = "Geteilt"
}

enum EventKind: String, CaseIterable, Identifiable {
    case request = "Paketabruf", download = "JCDS-Download", network = "Netzwerk", storage = "Speicher", service = "Dienst"
    var id: Self { self }
}

enum EventLevel: String, CaseIterable, Identifiable {
    case success = "Info", warning = "Warnung", error = "Fehler"
    var id: Self { self }
}

struct ObservedEvent: Identifiable {
    let id: String
    let time: Date
    let kind: EventKind
    let level: EventLevel
    let title: String
    var filename: String?
    var subnet: String?
    var clientIP: String?
    var origin: PackageOrigin?
    var status: Int?
    var method: String?
    var bytes: Int64?
    var milliseconds: Int?
    var note: String?
    var range: String?
    var contentRange: String?
    var clientKind: String?
    var upstreamMilliseconds: Int?
    var upstreamStatus: Int?
    var correlation: String?
    var incomplete = false

    func visibleClientIP(debugMode: Bool) -> String? { debugMode ? clientIP : nil }

    func matches(_ query: String, debugMode: Bool) -> Bool {
        let fields = [id, filename, subnet, title, status.map(String.init), correlation, visibleClientIP(debugMode: debugMode)]
        return query.isEmpty || fields.compactMap { $0 }.contains { $0.localizedStandardContains(query) }
    }
}

struct DemandInterval: Identifiable {
    let time: Date
    var requests = 0
    var cacheHits = 0
    var sharedRequests = 0
    var downloads = 0
    var id: Date { time }
}

struct SubnetDemand: Identifiable {
    let prefix: String
    let requests: Int
    var id: String { prefix }
}

struct InventoryEntry: Identifiable {
    let name: String
    let bytes: Int64
    let cached: Bool
    var id: String { name }
}

struct PackageDemand: Identifiable {
    let package: InventoryEntry
    let requests: Int
    var id: String { package.name }
}

struct CachePressure: Identifiable {
    let time: Date
    var rejectedForSpace = false
    var evictionAge: TimeInterval?
    var id: Date { time }

    var percent: Int {
        if rejectedForSpace { return 100 }
        guard let age = evictionAge else { return 0 }
        switch age / 86_400 {
        case ..<1: return 80
        case ..<7: return 60
        case ..<30: return 40
        default: return 20
        }
    }

    var explanation: String {
        switch percent {
        case 100: "Eine Anfrage wurde wegen Platzmangel abgelehnt."
        case 80: "Der Cache hat Inhalte verdrängt, die jünger als ein Tag waren."
        case 60: "Der Cache hat Inhalte verdrängt, die jünger als sieben Tage waren."
        case 40: "Der Cache hat Inhalte verdrängt, die jünger als 30 Tage waren."
        case 20: "Der Cache hat ältere Inhalte verdrängt."
        default: "Keine Verdrängung und keine Ablehnung wegen Platzmangel."
        }
    }
}

enum LinkDirection: String, CaseIterable { case rx = "Empfang", tx = "Versand" }

struct LinkInterface: Identifiable {
    let id: String
    let label: String
    let megabitsPerSecond: Double?
    var name: String { "\(label) (\(id))" }
}

struct LinkSample: Identifiable {
    let time: Date
    let receive: Double
    let send: Double
    var id: Date { time }
}

struct LinkIncident: Identifiable {
    let interface: String
    let started: Date
    let ended: Date
    let direction: LinkDirection
    let peak: Double
    let capacity: Double
    var id: Date { started }
    var duration: TimeInterval { ended.timeIntervalSince(started) }
}

struct ObservationSnapshot {
    let interval: DateInterval
    let demand: [DemandInterval]
    let intervalMinutes: Int
    let subnets: [SubnetDemand]
    let packages: [PackageDemand]
    let pressure: CachePressure
    let events: [ObservedEvent]
    let links: [LinkInterface]
    let linkSamples: [String: [LinkSample]]
    let incidents: [LinkIncident]

    var requests: Int { demand.reduce(0) { $0 + $1.requests } }
    var localHits: Int { demand.reduce(0) { $0 + $1.cacheHits } }
    var sharedRequests: Int { demand.reduce(0) { $0 + $1.sharedRequests } }
    var downloads: Int { demand.reduce(0) { $0 + $1.downloads } }
    var cachedPackages: Int { packages.filter(\.package.cached).count }
}

struct ObservationFeed {
    static let threshold = 70
    static let standard = Self()
    let end: Date
    let inventory: [InventoryEntry]
    let links: [LinkInterface] = [
        .init(id: "en0", label: "Ethernet", megabitsPerSecond: 1_000),
        .init(id: "en1", label: "WLAN", megabitsPerSecond: nil),
    ]
    private let events: [ObservedEvent]
    private let pressures: [CachePressure]
    private let incidents: [LinkIncident]

    init(end: Date = .now) {
        self.end = Date(timeIntervalSince1970: floor(end.timeIntervalSince1970 / 300) * 300)
        inventory = [
            .init(name: "Office-Update.pkg", bytes: 1_470_000_000, cached: true),
            .init(name: "Teams-Desktop.pkg", bytes: 585_000_000, cached: true),
            .init(name: "Endpoint-Agent.pkg", bytes: 186_000_000, cached: true),
            .init(name: "VPN-Client.pkg", bytes: 154_000_000, cached: true),
            .init(name: "Drucker-Treiber.pkg", bytes: 94_000_000, cached: true),
            .init(name: "Browser-Update.pkg", bytes: 283_000_000, cached: true),
            .init(name: "Developer-Tools.pkg", bytes: 8_400_000_000, cached: false),
        ]
        let anchor = self.end
        var rows: [ObservedEvent] = []
        let subnets = ["192.0.2.0/24", "192.0.2.0/24", "198.51.100.0/24", "192.0.2.0/24",
                       "198.51.100.0/24", "203.0.113.0/24", "2001:db8:12::/64", "192.0.2.0/24"]
        for step in 1...(35 * 24 * 4) {
            let time = anchor.addingTimeInterval(-900 * Double(step))
            let hour = Calendar.current.component(.hour, from: time)
            let weekday = Calendar.current.component(.weekday, from: time)
            let busy = (7...18).contains(hour) && (2...6).contains(weekday)
            let count = busy ? 12 + (step * 19) % 34 : 2 + (step * 11) % 6
            var activeFill: (id: String, package: InventoryEntry, until: Date)?
            for index in 0..<count {
                let seed = step * 73 + index
                let eventTime = time.addingTimeInterval(Double(index * 15))
                let follower = activeFill.flatMap { eventTime < $0.until && seed % 3 != 0 ? $0 : nil }
                let package = follower?.package ?? inventory[(seed * 37 + step) % inventory.count]
                let source: PackageOrigin = follower != nil ? .shared : seed % 19 == 0 ? .jcds : .local
                let failure = follower == nil && seed % 163 == 0
                let partial = !failure && seed % 29 == 0
                let head = !failure && !partial && seed % 37 == 0
                let id = String(format: "r-%08x", seed)
                let bytes = partial ? min(8_388_608, package.bytes) : package.bytes
                let duration = failure ? 45_000 : source == .local ? 45 + seed % 250 : 1_400 + seed % 8_000
                let fillID = source == .jcds ? "f-" + String(id.dropFirst(2)) : nil
                if let fillID, !failure {
                    activeFill = (fillID, package, eventTime.addingTimeInterval(55))
                }
                let subnet = subnets[(seed + index) % subnets.count]
                let clientIP = step <= 24 ? Self.exampleIP(subnet: subnet, seed: seed) : nil
                rows.append(.init(id: id, time: eventTime, kind: .request, level: failure ? .error : .success,
                                  title: failure ? "Upstream-Zeitüberschreitung" : "Paket ausgeliefert",
                                  filename: package.name, subnet: subnet, clientIP: clientIP,
                                  origin: failure ? nil : source, status: failure ? 504 : partial ? 206 : 200,
                                  method: head ? "HEAD" : "GET", bytes: failure || head ? 0 : bytes, milliseconds: duration,
                                  note: failure ? "Der Helper hat innerhalb des Zeitlimits keine Upstream-Antwort erhalten." : nil,
                                  range: partial ? "bytes=0-8388607" : nil,
                                  contentRange: partial ? "bytes 0-8388607/\(package.bytes)" : nil,
                                  clientKind: ["Jamf", "macOS", "curl"][seed % 3],
                                  upstreamMilliseconds: source == .jcds ? 220 + seed % 500 : nil,
                                  upstreamStatus: failure ? 504 : source == .jcds ? 200 : nil,
                                  correlation: fillID ?? follower?.id))
                if let fillID {
                    rows.append(.init(id: fillID, time: eventTime.addingTimeInterval(-1), kind: .download,
                                      level: failure ? .error : .success,
                                      title: failure ? "JCDS-Download fehlgeschlagen" : "JCDS-Download gestartet",
                                      filename: package.name, origin: .jcds, status: failure ? 504 : 200, correlation: id))
                }
            }
        }

        pressures = [
            .init(time: anchor.addingTimeInterval(-3_420), evictionAge: 2 * 86_400),
            .init(time: anchor.addingTimeInterval(-32_400), evictionAge: 13 * 86_400),
            .init(time: anchor.addingTimeInterval(-97_340), evictionAge: 6_600),
            .init(time: anchor.addingTimeInterval(-6 * 86_400), rejectedForSpace: true),
        ]
        incidents = [
            .init(interface: "en0", started: anchor.addingTimeInterval(-1_320), ended: anchor.addingTimeInterval(-1_140),
                  direction: .tx, peak: 941, capacity: 1_000),
            .init(interface: "en0", started: anchor.addingTimeInterval(-12_600), ended: anchor.addingTimeInterval(-12_450),
                  direction: .rx, peak: 867, capacity: 1_000),
            .init(interface: "en0", started: anchor.addingTimeInterval(-43_260), ended: anchor.addingTimeInterval(-43_140),
                  direction: .tx, peak: 912, capacity: 1_000),
        ]
        for (index, incident) in incidents.enumerated() {
            rows.append(.init(id: "network-\(index + 1)", time: incident.ended, kind: .network, level: .warning,
                              title: "Hohe Link-Auslastung auf \(incident.interface)",
                              note: "\(incident.direction.rawValue): \(Int(incident.peak)) von \(Int(incident.capacity)) Mbit/s während \(Int(incident.duration)) s."))
        }
        for (index, pressure) in pressures.enumerated() {
            rows.append(.init(id: "storage-\(index + 1)", time: pressure.time, kind: .storage,
                              level: pressure.rejectedForSpace ? .error : .warning,
                              title: "Cache-Druck bei \(pressure.percent) %",
                              status: pressure.rejectedForSpace ? 507 : nil, note: pressure.explanation))
        }
        rows.append(.init(id: "helper-0001", time: anchor.addingTimeInterval(-360), kind: .service, level: .success,
                          title: "Helper neu gestartet", note: "Der Messverlauf ist weiterhin verfügbar."))
        events = rows.sorted { $0.time > $1.time }
    }

    private static func exampleIP(subnet: String, seed: Int) -> String {
        let host = 10 + seed % 210
        if subnet.hasSuffix("/64") { return "2001:db8:12::" + String(host, radix: 16) }
        return String(subnet.dropLast(5)) + "." + String(host)
    }

    func snapshot(range: ObservationRange, retention: Int) -> ObservationSnapshot {
        let interval = range.interval(ending: end, retention: retention)
        let available = DateInterval(start: max(interval.start, end.addingTimeInterval(-35 * 86_400)), end: end)
        let events = events.filter { available.contains($0.time) }
        let span: TimeInterval = available.duration > 7 * 86_400 ? 86_400 : available.duration > 86_400 ? 14_400 :
            available.duration > 21_600 ? 1_800 : available.duration > 3_600 ? 900 : 300
        var buckets = stride(from: 0.0, to: available.duration, by: span)
            .map { DemandInterval(time: available.start.addingTimeInterval($0)) }
        var subnetCounts: [String: Int] = [:]
        var packageCounts: [String: Int] = [:]
        for event in events {
            let offset = event.time.timeIntervalSince(available.start)
            let index = min(Int(offset / span), buckets.count - 1)
            if event.kind == .request {
                buckets[index].requests += 1
                if event.origin == .local { buckets[index].cacheHits += 1 }
                if event.origin == .shared { buckets[index].sharedRequests += 1 }
                if let subnet = event.subnet { subnetCounts[subnet, default: 0] += 1 }
                if let filename = event.filename { packageCounts[filename, default: 0] += 1 }
            } else if event.kind == .download {
                buckets[index].downloads += 1
            }
        }
        let subnets = subnetCounts.map { SubnetDemand(prefix: $0.key, requests: $0.value) }
            .sorted { ($0.requests, $0.prefix) > ($1.requests, $1.prefix) }
        let packages = inventory.map { PackageDemand(package: $0, requests: packageCounts[$0.name, default: 0]) }
            .sorted { ($0.requests, $0.package.name) > ($1.requests, $1.package.name) }
        let pressure = pressures.filter { available.contains($0.time) }.max { $0.percent < $1.percent }
            ?? .init(time: end)
        let incidents = incidents.filter { available.contains($0.ended) }
        let samples = Dictionary(uniqueKeysWithValues: links.map { link in
            let step = max(300, span / 2)
            let series = stride(from: 0.0, to: available.duration, by: step).enumerated().map { index, offset in
                let time = available.start.addingTimeInterval(offset)
                let seed = Int(time.timeIntervalSince1970 / 300) + index % 5
                let incident = incidents.first { $0.interface == link.id && $0.started <= time && time < $0.ended.addingTimeInterval(step) }
                let receive = incident?.direction == .rx ? incident?.peak ?? 0 : Double((seed * 19) % 140 + 18)
                let send = incident?.direction == .tx ? incident?.peak ?? 0 : Double((seed * 41) % 380 + 35)
                return LinkSample(time: time, receive: link.id == "en0" ? receive : receive / 5,
                                  send: link.id == "en0" ? send : send / 8)
            }
            return (link.id, series)
        })
        return .init(interval: available, demand: buckets, intervalMinutes: Int(span / 60), subnets: subnets, packages: packages,
                     pressure: pressure, events: events, links: links, linkSamples: samples, incidents: incidents)
    }
}
