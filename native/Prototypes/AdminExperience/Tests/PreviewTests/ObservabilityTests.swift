import Foundation
import Testing
@testable import JCDSAdminPreview

struct ObservabilityTests {
    @Test func cachePressureUsesAdmissionAndStrictEvictionAgeThresholds() {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(CachePressure(time: time, rejectedForSpace: true, evictionAge: 0).percent == 100)
        #expect(CachePressure(time: time, evictionAge: 86_399).percent == 80)
        #expect(CachePressure(time: time, evictionAge: 86_400).percent == 60)
        #expect(CachePressure(time: time, evictionAge: 604_800).percent == 40)
        #expect(CachePressure(time: time, evictionAge: 2_592_000).percent == 20)
        #expect(CachePressure(time: time).percent == 0)
    }

    @Test func aggregateTrafficMatchesEventsAndHonoursRetention() {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let feed = ObservationFeed(end: end)
        let report = feed.snapshot(range: .retained, retention: 1)
        let requests = report.events.filter { $0.kind == .request }
        #expect(report.interval.duration == 86_400)
        #expect(report.events.allSatisfy { report.interval.contains($0.time) })
        #expect(report.requests == requests.count)
        #expect(report.localHits == requests.filter { $0.origin == .local }.count)
        let shared = requests.filter { $0.origin == .shared }
        #expect(report.sharedRequests == shared.count)
        #expect(!shared.isEmpty)
        let downloads = Dictionary(uniqueKeysWithValues: report.events.filter { $0.kind == .download }.map { ($0.id, $0) })
        for event in shared {
            let fill = event.correlation.flatMap { downloads[$0] }
            #expect(fill?.filename == event.filename)
        }
        #expect(report.downloads == report.events.filter { $0.kind == .download }.count)
        #expect(report.downloads > 0)
        #expect(report.subnets.reduce(0) { $0 + $1.requests } == report.requests)
        #expect(report.packages.reduce(0) { $0 + $1.requests } == report.requests)
        #expect(report.cachedPackages == 6)
        #expect(report.pressure.percent == 60)
        #expect(feed.snapshot(range: .retained, retention: 30).pressure.percent == 100)
    }

    @Test func downloadActivityUsesTheSelectedRangeAndKeepsIndependentPeaks() throws {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let hour = ObservationRange.hour.interval(ending: end, retention: 30)
        let day = ObservationRange.day.interval(ending: end, retention: 30)
        let minutePeaks = DownloadActivity.preview(interval: hour, range: .hour)
        let quarterHourPeaks = DownloadActivity.preview(interval: day, range: .day)
        #expect(minutePeaks.points.count == 60)
        #expect(quarterHourPeaks.points.count == 96)
        #expect(quarterHourPeaks.current.clients == 3)
        #expect(quarterHourPeaks.current.jcds == 1)
        let finalQuarter = try #require(quarterHourPeaks.points.last)
        let finalMinutes = minutePeaks.points.suffix(15)
        #expect(finalQuarter.peak.clients == finalMinutes.map(\.peak.clients).max())
        #expect(finalQuarter.peak.jcds == finalMinutes.map(\.peak.jcds).max())
        #expect(quarterHourPeaks.points.contains { $0.peak.clients >= 10 && $0.peak.jcds < $0.peak.clients })
    }

    @Test func debugModeControlsClientIPAddressVisibilityAndSearch() throws {
        let feed = ObservationFeed(end: Date(timeIntervalSince1970: 1_800_000_000))
        let events = feed.snapshot(range: .retained, retention: 1).events
        let captured = try #require(events.first { $0.clientIP != nil })
        let address = try #require(captured.clientIP)
        let older = try #require(events.first { $0.kind == .request && $0.clientIP == nil })
        #expect(captured.visibleClientIP(debugMode: false) == nil)
        #expect(!captured.matches(address, debugMode: false))
        #expect(captured.visibleClientIP(debugMode: true) == address)
        #expect(captured.matches(address, debugMode: true))
        #expect(older.visibleClientIP(debugMode: true) == nil)
        let subnet = try #require(captured.subnet)
        #expect(captured.matches(subnet, debugMode: false))
    }

    @MainActor
    @Test func debugSettingAppliesLocallyAndCanBeForcedByProfile() {
        let preferences = Preferences()
        #expect(!preferences.metricsDebugEnabled)
        preferences.set(.metricsDebugMode, to: "true")
        #expect(!preferences.metricsDebugEnabled)
        preferences.apply()
        #expect(preferences.metricsDebugEnabled)
        preferences.set(.metricsDebugMode, to: "false")
        preferences.apply()
        preferences.changeProfile(.debug)
        preferences.set(.metricsDebugMode, to: "false")
        #expect(preferences.metricsDebugEnabled)
        #expect(!preferences.hasChanges)
        preferences.changeProfile(nil)
        #expect(!preferences.metricsDebugEnabled)
    }

    @MainActor
    @Test func profileCanForceThirtyDayRetentionAndPreserveLocalValue() {
        let preferences = Preferences()
        #expect(preferences.active[.metricsRetentionDays] == "30")
        preferences.set(.metricsRetentionDays, to: "14")
        preferences.apply()
        preferences.changeProfile(.valid)
        #expect(preferences.active[.metricsRetentionDays] == "30")
        preferences.changeProfile(nil)
        #expect(preferences.active[.metricsRetentionDays] == "14")
    }
}
