import AppKit
import Foundation
import Observation
import PlatformIPC
import WidgetKit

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

enum FeedState: Equatable {
    case loading, unconfigured, applyingSettings, activationFailed, empty, live, notReady, offline
    case bootstrapTLS, httpsUnavailable, expired
    case draining(managed: Bool?), paused(managed: Bool?)

    var title: String {
        switch self {
        case .loading: "Messwerte werden geladen"
        case .unconfigured: "Cache noch nicht eingerichtet"
        case .applyingSettings: "Cache wird eingerichtet"
        case .activationFailed: "Cache konnte nicht aktiviert werden"
        case .empty: "HTTPS noch nicht bereit"
        case .live: "Bereit"
        case .notReady: "Cache nicht bereit"
        case .offline: "Gateway nicht erreichbar"
        case .bootstrapTLS: "HTTPS aktiv · selbstsigniertes Zertifikat"
        case .httpsUnavailable: "HTTPS nicht bereit"
        case .draining(let managed): managed == true ? "MDM-Pause · Downloads laufen aus" : "Pause · Downloads laufen aus"
        case .paused(.some(true)): "Durch MDM pausiert"
        case .paused(.some(false)): "Lokal pausiert"
        case .paused(nil): "Pausiert"
        case .expired: "Zertifikat abgelaufen"
        }
    }
}

enum GatewayTLSWarning: Equatable {
    case bootstrap, missing, inactive, expired
    case replacement(TLSIdentityStatus.Change)

    var detail: String {
        switch self {
        case .bootstrap: "HTTPS verwendet das selbstsignierte Startzertifikat."
        case .missing: "Kein Serverzertifikat verfügbar."
        case .inactive: "Das Serverzertifikat ist derzeit nicht für HTTPS aktiv."
        case .expired: "Das Serverzertifikat ist abgelaufen."
        case .replacement(.awaitingCertificate): "Das bisherige Zertifikat bleibt aktiv. Ein passendes Ersatz-Zertifikat steht aus."
        case .replacement(.invalidCertificate): "Das bisherige Zertifikat bleibt aktiv. Das Ersatz-Zertifikat wurde abgelehnt."
        case .replacement(.invalidNames): "Das bisherige Zertifikat bleibt aktiv. Prüfe die angeforderten DNS-Namen."
        case .replacement(.requestUnavailable): "Das bisherige Zertifikat bleibt aktiv. Der CSR ist derzeit nicht verfügbar."
        }
    }

    var blocksHTTPS: Bool { self == .missing || self == .inactive || self == .expired }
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
    private var histories: [ObservationRange: History] = [:]
    private var resolvedRange: ObservationRange?
    private(set) var failedRange: ObservationRange?
    var historySnapshot: History? { resolvedRange.flatMap { histories[$0] } }

    struct History {
        let range: ObservationRange
        let snapshot: ObservationSnapshot
        let receivedAt: Date
    }
    @ObservationIgnored private var observationRequest = 0
    @ObservationIgnored private var statusRequest = 0
    @ObservationIgnored private var chartWidgetNeedsReload = false
    @ObservationIgnored private var chartWidgetReloadedAt: ContinuousClock.Instant?
    private(set) var repairingFolder = false
    private(set) var folderRepairMessage: String?
    private(set) var updatingGatewayPause = false
    private(set) var gatewayPauseMessage: String?
    private(set) var tlsWarning: GatewayTLSWarning?
    var gatewayPause: GatewayPausePolicy? { helper?.settings?.gatewayPause }
    var canChangeGatewayPause: Bool {
        gatewayPause?.isManaged == false && gateway?.gatewayAvailability != .draining
            && !updatingGatewayPause
    }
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

    func setGatewayPaused(_ paused: Bool) async {
        guard canChangeGatewayPause, gatewayPause?.isPaused != paused else { return }
        updatingGatewayPause = true
        gatewayPauseMessage = nil
        defer { updatingGatewayPause = false }
        do {
            let change = CacheSettingsChange(expectedLocal: [:], values: [:], removed: [], gatewayPaused: paused)
            try await CacheSettingsClient.requestChange(change, team: team)
        } catch CacheSettingsError.cancelled {
            return
        } catch {
            gatewayPauseMessage = error.localizedDescription
        }
        await refreshStatus()
    }

    func poll() async {
        while !Task.isCancelled {
            await refreshStatus()
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    func refreshStatus() async {
        statusRequest &+= 1
        let request = statusRequest
        async let gatewayRead = try? StatusClient.read(.gateway, team: team)
        async let helperRead = try? StatusClient.read(.helper, team: team)
        let (gateway, helper) = await (gatewayRead, helperRead)
        guard !Task.isCancelled, request == statusRequest else { return }
        record(gateway: gateway, helper: helper, at: .now)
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
        resolvedRange = range
        if let snapshot = response?.snapshot {
            let previous = histories[range]?.snapshot
            histories[range] = History(range: range, snapshot: snapshot, receivedAt: .now)
            failedRange = nil
            refreshChartWidget(with: snapshot, replacing: previous)
        } else {
            failedRange = range
        }
    }

    private func refreshChartWidget(with snapshot: ObservationSnapshot, replacing previous: ObservationSnapshot?) {
        chartWidgetNeedsReload = chartWidgetNeedsReload
            || previous?.demand != snapshot.demand
            || previous?.downloadActivity != snapshot.downloadActivity
            || previous?.links != snapshot.links
            || previous?.linkSamples != snapshot.linkSamples
            || previous?.subnets != snapshot.subnets

        // WidgetKit schedules background updates. Coalesce changes observed
        // by the foreground app without adding a second telemetry poll.
        let now = ContinuousClock.now
        guard NSApplication.shared.isActive, chartWidgetNeedsReload,
              chartWidgetReloadedAt.map({ $0.duration(to: now) >= .seconds(60) }) ?? true else { return }
        chartWidgetNeedsReload = false
        chartWidgetReloadedAt = now
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetMetrics.chartKind)
    }

    func record(gateway: Status?, helper: Status?, at time: Date) {
        let previousIssue = cacheFolderIssue
        self.gateway = gateway
        self.helper = helper
        tlsWarning = Self.tlsWarning(for: gateway, at: time)
        let managedPause = helper?.settings.map {
            $0.gatewayPause?.isManaged ?? $0.forced.contains(CacheSettingsChange.gatewayPausedKey)
        }
        if cacheFolderIssue != previousIssue { folderRepairMessage = nil }
        history.removeAll { $0.time < time.addingTimeInterval(-86_400) }
        if gateway?.gatewayAvailability == .paused {
            state = .paused(managed: managedPause)
            missedSample = true
            return
        }
        if tlsWarning == .expired {
            state = .expired
            missedSample = true
            return
        }
        guard let cache = gateway?.cache else {
            if tlsWarning?.blocksHTTPS == true {
                state = .httpsUnavailable
                missedSample = true
                return
            }
            if gateway?.gatewayAvailability == .draining {
                state = .draining(managed: managedPause)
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
        if gateway?.gatewayAvailability == .draining {
            state = .draining(managed: managedPause)
        } else if tlsWarning?.blocksHTTPS == true {
            state = .httpsUnavailable
        } else if !cache.ready {
            state = .notReady
        } else {
            state = tlsWarning == .bootstrap ? .bootstrapTLS : .live
        }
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

    private static func tlsWarning(for gateway: Status?, at time: Date) -> GatewayTLSWarning? {
        guard let gateway else { return nil }
        let tls = gateway.tlsIdentity
        if gateway.gatewayAvailability == .expired || tls?.certificate.map({ $0.validUntil <= time }) == true {
            return .expired
        }
        if gateway.gatewayAvailability == .paused || gateway.gatewayAvailability == .draining { return nil }
        guard let certificate = tls?.certificate else {
            if gateway.cache != nil { return .missing }
            switch tls?.change {
            case .awaitingCertificate, .invalidCertificate, .invalidNames: return .missing
            default: return nil
            }
        }
        guard tls?.isServing == true else { return .inactive }
        if certificate.source == .bootstrap { return .bootstrap }
        return tls?.change.map(GatewayTLSWarning.replacement)
    }

    func samples(in range: TimeRange) -> [MetricSample] {
        guard let latest else { return [] }
        let observations = historySnapshot?.snapshot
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
