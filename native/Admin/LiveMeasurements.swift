import Foundation
import Observation
import PlatformIPC

struct TimeRange: Equatable {
    let hours: Int

    var intervalMinutes: Int {
        switch hours {
        case ...1: 5
        case ...6: 15
        case ...24: 60
        case ...168: 240
        default: 1_440
        }
    }

    var pointStride: TimeInterval {
        switch hours {
        case ...1: 15
        case ...6: 60
        case ...24: 240
        case ...168: 7_200
        default: 43_200
        }
    }
}

enum ObservationRange: String, CaseIterable, Identifiable {
    case hour = "1 Std.", sixHours = "6 Std.", day = "24 Std.", week = "7 Tage", retained = "Gesamt"
    var id: Self { self }
    var hours: Int? {
        switch self {
        case .hour: 1
        case .sixHours: 6
        case .day: 24
        case .week: 168
        case .retained: nil
        }
    }
}

enum FeedState {
    case loading, unconfigured, applyingSettings, activationFailed, empty, live, notReady, offline, draining, paused, expired

    var showsCachedSamples: Bool {
        switch self {
        case .unconfigured, .applyingSettings, .activationFailed, .empty, .offline, .paused, .expired: true
        case .loading, .live, .notReady, .draining: false
        }
    }

    var title: String {
        switch self {
        case .loading: "Messwerte werden geladen"
        case .unconfigured: "Cache noch nicht eingerichtet"
        case .applyingSettings: "Cache wird eingerichtet"
        case .activationFailed: "Cache konnte nicht aktiviert werden"
        case .empty: "Noch keine Messwerte"
        case .live: "Bereit"
        case .notReady: "Cache nicht bereit"
        case .offline: "Gateway nicht erreichbar"
        case .draining: "MDM-Pause · Downloads laufen aus"
        case .paused: "Durch MDM pausiert"
        case .expired: "Zertifikat abgelaufen"
        }
    }
}

struct MetricSample: Identifiable {
    let time: Date
    let fill: FillMetrics?
    let availableGiB: Double?
    let minimumFreeBytes: Int64
    let segment: Int

    var id: Date { time }

    static func gibibytes(_ bytes: Int64) -> Double { Double(bytes) / 1_073_741_824 }
}

struct ResultInterval: Identifiable {
    let start: Date
    let end: Date
    var requests: Int
    var localHits: Int
    var failed: Int

    var id: Date { end }
}

@MainActor
@Observable
final class LiveMeasurements {
    private(set) var state = FeedState.loading
    private(set) var gateway: Status?
    private(set) var helper: Status?
    private(set) var latest: MetricSample?
    private(set) var traffic: GatewayTrafficStatus?
    private(set) var observations: ObservationSnapshot?
    private(set) var observationsUnavailable = false
    @ObservationIgnored private var observationRequest = 0
    private(set) var repairingFolder = false
    private(set) var folderRepairMessage: String?
    var cacheFolderIssue: CacheFolderIssue? { helper?.cacheFolderIssue ?? gateway?.cacheFolderIssue }
    var canRepairCacheFolder: Bool { helper != nil && cacheFolderIssue?.repairable == true && !repairingFolder }
    var debugEnabled: Bool { helper?.settings?.active[CacheSetting.metricsDebugMode.rawValue]?.boolean == true }

    private var history: [MetricSample] = []
    private var segment = 0
    private var missedSample = false

    var team: String { Bundle.main.object(forInfoDictionaryKey: "JCDSDeveloperTeam") as? String ?? "" }

    func repairCacheFolder() async {
        guard canRepairCacheFolder else { return }
        repairingFolder = true
        folderRepairMessage = nil
        defer { repairingFolder = false }
        do {
            try await CacheSettingsClient.requestCacheFolderRepair(team: team)
            folderRepairMessage = "Berechtigungen repariert. Die Dienste starten."
        } catch {
            folderRepairMessage = error.localizedDescription
        }
    }

    func poll() async {
        while !Task.isCancelled {
            async let gatewayRead = try? StatusClient.read(.gateway, team: team)
            async let helperRead = try? StatusClient.read(.helper, team: team)
            let (gateway, helper) = await (gatewayRead, helperRead)
            guard !Task.isCancelled else { return }
            record(gateway: gateway, helper: helper, at: .now)
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    func pollObservations(_ range: ObservationRange) async {
        while !Task.isCancelled {
            await refreshObservations(range)
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    func refreshObservations(_ range: ObservationRange) async {
        observationRequest &+= 1
        let request = observationRequest
        let response = try? await StatusClient.readObservations(.init(hours: range.hours), team: team)
        guard !Task.isCancelled, request == observationRequest else { return }
        if let snapshot = response?.snapshot {
            observations = snapshot
            observationsUnavailable = false
        } else {
            observationsUnavailable = true
        }
    }

    func record(gateway: Status?, helper: Status?, at time: Date) {
        let previousIssue = cacheFolderIssue
        self.gateway = gateway
        self.helper = helper
        if cacheFolderIssue != previousIssue { folderRepairMessage = nil }
        history.removeAll { $0.time < time.addingTimeInterval(-86_400) }
        guard let cache = gateway?.cache else {
            if gateway?.gatewayAvailability == .paused || gateway?.gatewayAvailability == .expired {
                state = gateway?.gatewayAvailability == .paused ? .paused : .expired
                missedSample = true
                return
            }
            switch helper?.settings?.phase {
            case .unconfigured:
                state = .unconfigured
            case .applying:
                state = .applyingSettings
            case .failed, .invalidProfile:
                state = .activationFailed
            default:
                state = gateway == nil ? .offline : .empty
            }
            missedSample = true
            return
        }
        state = gateway?.gatewayAvailability == .draining ? .draining : (cache.ready ? .live : .notReady)
        let old = latest
        if missedSample || old.map({ time.timeIntervalSince($0.time) > 15 }) == true
            || old?.fill?.sessionID != cache.helper?.sessionID
            || (old?.fill == nil) != (cache.helper == nil)
            || old.map({ ($0.fill?.completed ?? 0) > (cache.helper?.completed ?? 0)
                || ($0.fill?.failed ?? 0) > (cache.helper?.failed ?? 0) }) == true {
            segment += 1
        }
        missedSample = false
        let sample = MetricSample(time: time, fill: cache.helper, availableGiB: cache.availableBytes.map(MetricSample.gibibytes),
                                  minimumFreeBytes: cache.minimumFreeBytes, segment: segment)
        latest = sample
        traffic = cache.traffic
        history.append(sample)
    }

    func samples(in range: TimeRange) -> [MetricSample] {
        guard let latest else { return [] }
        let cutoff = observations?.interval.start ?? latest.time.addingTimeInterval(-Double(range.hours * 3_600))
        var observed: [MetricSample] = []
        var persistedSegment = 0
        for reading in observations?.serviceReadings ?? [] {
            if let previous = observed.last, previous.fill?.sessionID != reading.fill?.sessionID
                || reading.time.timeIntervalSince(previous.time) > max(45, range.pointStride * 2) {
                persistedSegment += 1
            }
            observed.append(MetricSample(time: reading.time, fill: reading.fill,
                                         availableGiB: reading.availableBytes.map(MetricSample.gibibytes),
                                         minimumFreeBytes: reading.minimumFreeBytes, segment: persistedSegment))
        }
        var selected: [MetricSample] = []
        for item in (observed.isEmpty ? history : observed) where item.time >= cutoff {
            guard let previous = selected.last else {
                selected.append(item)
                continue
            }
            if previous.segment == item.segment, item.time.timeIntervalSince(previous.time) < range.pointStride,
               item.id != latest.id {
                continue
            }
            selected.append(item)
        }
        return selected
    }

    func results(in range: TimeRange) -> [ResultInterval] {
        guard let traffic else { return [] }
        let cutoff = traffic.observedAt.addingTimeInterval(-Double(range.hours * 3_600))
        let duration = Double(range.intervalMinutes * 60)
        var grouped: [Date: ResultInterval] = [:]
        for bucket in traffic.history where bucket.start.addingTimeInterval(300) > cutoff {
            let start = Date(timeIntervalSinceReferenceDate: floor(bucket.start.timeIntervalSinceReferenceDate / duration) * duration)
            let interval = ResultInterval(start: max(start, cutoff, traffic.startedAt),
                                          end: min(start.addingTimeInterval(duration), traffic.observedAt),
                                          requests: 0, localHits: 0, failed: 0)
            grouped[start, default: interval].requests += bucket.requests
            grouped[start, default: interval].localHits += bucket.localHits
            grouped[start, default: interval].failed += bucket.failures
        }
        return grouped.values.sorted { $0.start < $1.start }
    }
}

extension FormatStyle where Self == Date.FormatStyle {
    static var monitorTime: Date.FormatStyle { .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second() }
}
