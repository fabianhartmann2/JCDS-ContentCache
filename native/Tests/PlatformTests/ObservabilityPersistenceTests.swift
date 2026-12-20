import CoreFoundation
import Foundation
import NIOHTTP1
import PlatformIPC
import Testing
@testable import CacheTransfer

struct ObservabilityPersistenceTests {
    @Test func servicesSummarizeCompletedUpstreamTransfersForTheSelectedRange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-service-history-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ObservabilityStore(directory: directory.path)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        var old = ObservedEvent(time: now.addingTimeInterval(-7_200), kind: .download, level: .success, title: "Verified")
        old.bytes = 40
        store.record(old)
        var verified = ObservedEvent(time: now.addingTimeInterval(-180), kind: .download, level: .success, title: "Verified")
        verified.bytes = 100
        store.record(verified)
        var failed = ObservedEvent(time: now.addingTimeInterval(-120), kind: .download, level: .error, title: "Interrupted")
        failed.bytes = 20
        failed.upstreamFailure = .connection
        store.record(failed)
        var zeroByteFailure = ObservedEvent(time: now.addingTimeInterval(-90), kind: .download, level: .error, title: "HTTP error")
        zeroByteFailure.bytes = 0
        zeroByteFailure.upstreamStatus = 403
        zeroByteFailure.upstreamFailure = .http
        store.record(zeroByteFailure)
        var started = ObservedEvent(time: now.addingTimeInterval(-60), kind: .download, level: .success, title: "Started")
        started.startedDownload = true
        store.record(started)
        store.record(.init(time: now.addingTimeInterval(-30), kind: .download, level: .error, title: "Fill could not start"))
        var denied = ObservedEvent(time: now.addingTimeInterval(-15), kind: .storage, level: .error, title: "Storage rejection")
        denied.pressure = 100
        store.record(denied)

        let summary = ObservationQuery(hours: nil, serviceDetails: .summary)
        for _ in 0..<100 {
            if try store.query(summary, policy: .standard, cacheRoot: nil, now: now).serviceDiagnostics?.recentStorageRejection != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let reopened = try ObservabilityStore(directory: directory.path)
        let latest = try #require(reopened.query(summary, policy: .standard, cacheRoot: nil, now: now).serviceDiagnostics)
        #expect(latest.recentStorageRejection == denied.time)
        #expect(latest.lastTransfer?.time == zeroByteFailure.time)
        #expect(latest.lastTransfer?.httpStatus == 403 && latest.lastTransfer?.failure == .http)
        #expect(latest.upstreamHistory == nil)

        let hour = try #require(reopened.query(.init(hours: 1, serviceDetails: .upstreamHistory),
                                               policy: .standard, cacheRoot: nil, now: now).serviceDiagnostics?.upstreamHistory)
        #expect(hour.intervalMinutes == 1)
        #expect(hour.verified == 1 && hour.failed == 2 && hour.bytes == 120)
        let sixHours = try #require(reopened.query(.init(hours: 6, serviceDetails: .upstreamHistory),
                                                   policy: .standard, cacheRoot: nil, now: now).serviceDiagnostics?.upstreamHistory)
        #expect(sixHours.intervalMinutes == 5)
        #expect(sixHours.verified == 2 && sixHours.failed == 2 && sixHours.bytes == 160)
        let later = try reopened.query(summary, policy: .standard, cacheRoot: nil, now: now.addingTimeInterval(900))
        #expect(later.serviceDiagnostics?.recentStorageRejection == nil)
        #expect(later.serviceDiagnostics?.lastTransfer?.time == zeroByteFailure.time)
    }

    private func recordDownloadSample(_ store: ObservabilityStore, clients: Int, jcds: Int?, at time: Date) {
        store.updateDownloadCount(clients, service: .gateway, at: time)
        store.flushDownloadActivity(service: .gateway, at: time, includingCurrent: true)
        if let jcds {
            store.updateDownloadCount(jcds, service: .helper, at: time)
            store.flushDownloadActivity(service: .helper, at: time, includingCurrent: true)
        }
    }

    @Test func rollupsAndPrivateEventsSurviveOpeningAnotherConnection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-observation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: 1_800_000_030)
        do {
            let writer = try ObservabilityStore(directory: dir.path)
            for (index, source) in [PackageOrigin.local, .jcds, .shared, .shared].enumerated() {
                var event = ObservedEvent(id: "r-\(index)", time: now.addingTimeInterval(-Double(60 - 2 * index)),
                                          kind: .request, level: .success, title: "Paket ausgeliefert")
                event.clientIP = index == 0 ? "192.0.2.21" : nil
                event.origin = source
                event.subnet = "192.0.2.0/24"
                event.filename = "fixture.pkg"
                writer.record(event)
            }
            var started = ObservedEvent(id: "f-1", time: now.addingTimeInterval(-55), kind: .download, level: .success, title: "Download")
            started.startedDownload = true
            writer.record(started)
            let completed = ObservedEvent(id: "f-2", time: now.addingTimeInterval(-54), kind: .download, level: .success, title: "Verifiziert")
            writer.record(completed)
            var pressure = ObservedEvent(time: now.addingTimeInterval(-53), kind: .storage, level: .warning, title: "Verdrängt")
            pressure.pressure = 60
            writer.record(pressure)
            writer.record(.init(time: now.addingTimeInterval(-52), fill: nil, availableBytes: 900, minimumFreeBytes: 100))
            writer.record(.init(id: "old", time: now.addingTimeInterval(-172_800), kind: .request, level: .success, title: "Alt"))
            _ = try writer.query(.init(hours: 1), policy: .standard, cacheRoot: nil, now: now)
            // The writer may split enqueued events across two serial batches.
            _ = try writer.query(.init(hours: 1), policy: .standard, cacheRoot: nil, now: now)
        }

        let reader = try ObservabilityStore(directory: dir.path)
        let snapshot = try #require(try reader.query(.init(hours: 1), policy: .standard, cacheRoot: nil, now: now).snapshot)
        #expect(snapshot.interval.duration == 3_600)
        let next = try #require(try reader.query(.init(hours: 1), policy: .standard, cacheRoot: nil,
                                                  now: now.addingTimeInterval(45)).snapshot)
        #expect(next.demand.first?.time == snapshot.demand.first?.time.addingTimeInterval(60))
        #expect(snapshot.demand.filter { $0.requests > 0 }.map(\.time) ==
                next.demand.filter { $0.requests > 0 }.map(\.time))
        #expect(snapshot.requests == 4)
        #expect(snapshot.localHits == 1)
        #expect(snapshot.downloads == 1)
        #expect(snapshot.sharedRequests == 2)
        #expect(snapshot.subnets.first?.requests == 4)
        #expect(snapshot.packages.first?.requests == 4)
        #expect(snapshot.pressure.percent == 60)
        #expect(snapshot.serviceReadings.first?.availableBytes == 900)

        let search = ObservationQuery(hours: 1, eventsOnly: true, search: "192.0.2.21")
        let ordinary = try reader.query(search, policy: .standard, cacheRoot: nil, now: now)
        #expect(ordinary.events.isEmpty)
        let debug = ObservabilityPolicy(values: [CacheSetting.metricsDebugMode.rawValue: .boolean(true)])
        let detailed = try reader.query(search, policy: debug, cacheRoot: nil, now: now)
        #expect(detailed.events.map(\.clientIP) == ["192.0.2.21"])
        let short = ObservabilityPolicy(values: [CacheSetting.metricsRetentionDays.rawValue: .integer(1)])
        reader.expire(retentionDays: short.retentionDays, now: now)
        let remaining = try reader.query(.init(hours: nil, eventsOnly: true), policy: .standard, cacheRoot: nil, now: now)
        #expect(remaining.events.allSatisfy { $0.clientIP == nil && $0.id != "old" })
    }

    @Test func liveEventsContinueAcrossPagesAndIncludeLateWrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-live-events-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = try ObservabilityStore(directory: dir.path)
        let reader = try ObservabilityStore(directory: dir.path)
        let now = Date(timeIntervalSince1970: 1_800_000_300)
        writer.record(.init(id: "initial", time: now.addingTimeInterval(-1), kind: .request, level: .error, title: "Paket"))
        let initialQuery = ObservationQuery(hours: 1, eventsOnly: true, level: .error)
        _ = try writer.query(initialQuery, policy: .standard, cacheRoot: nil, now: now)
        let initial = try reader.query(initialQuery, policy: .standard, cacheRoot: nil, now: now)
        #expect(initial.events.map(\.id) == ["initial"])
        var sequence = try #require(initial.eventSequence)

        for index in 0..<530 {
            writer.record(.init(id: "live-\(index)", time: now.addingTimeInterval(-120),
                                kind: .request, level: .error, title: "Paket"))
        }
        writer.record(.init(id: "ignored", time: now, kind: .request, level: .success, title: "Paket"))
        for _ in 0..<4 { _ = try writer.query(initialQuery, policy: .standard, cacheRoot: nil, now: now) }

        var received: [String] = []
        for expectedCount in [250, 250, 30] {
            let poll = ObservationQuery(hours: 1, eventsOnly: true, level: .error, afterEventSequence: sequence)
            let page = try reader.query(poll, policy: .standard, cacheRoot: nil, now: now)
            #expect(page.events.count == expectedCount)
            #expect(page.hasMore == (expectedCount == 250))
            received += page.events.map(\.id)
            sequence = try #require(page.eventSequence)
        }
        #expect(received == (0..<530).map { "live-\($0)" })
        let caughtUp = try reader.query(.init(hours: 1, eventsOnly: true, afterEventSequence: sequence),
                                        policy: .standard, cacheRoot: nil, now: now)
        #expect(caughtUp.events.isEmpty)
        let dashboard = try #require(try reader.query(.init(hours: 1), policy: .standard, cacheRoot: nil, now: now).snapshot)
        #expect(dashboard.intervalMinutes == dashboard.downloadActivity?.intervalMinutes)
        #expect(dashboard.requests == 532)
        #expect(dashboard.demand.contains { $0.requests == 530 && $0.cacheHits == 0 && $0.downloads == 0 })

        let later = now.addingTimeInterval(172_800)
        writer.expire(retentionDays: 1, now: later)
        writer.record(.init(id: "after-expiry", time: later, kind: .request, level: .success, title: "Paket"))
        _ = try writer.query(initialQuery, policy: .standard, cacheRoot: nil, now: later)
        let afterExpiry = try reader.query(.init(hours: 1, eventsOnly: true, afterEventSequence: sequence),
                                           policy: .standard, cacheRoot: nil, now: later)
        #expect(afterExpiry.events.map(\.id) == ["after-expiry"])
        #expect(try #require(afterExpiry.eventSequence) > sequence)
    }

    @Test func downloadActivityKeepsIndependentPeaksAndUnknownSamplesAcrossRestarts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-download-activity-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let now = base.addingTimeInterval(360)
        do {
            let writer = try ObservabilityStore(directory: dir.path)
            let samples: [(TimeInterval, Int, Int?)] = [(7, 5, 2), (12, 8, 0), (14, 3, nil), (67, 4, 6),
                                                        (127, 0, nil), (247, 0, 0)]
            for (offset, clients, jcds) in samples {
                recordDownloadSample(writer, clients: clients, jcds: jcds, at: base.addingTimeInterval(offset))
            }
            recordDownloadSample(writer, clients: 40, jcds: 10, at: base.addingTimeInterval(-172_800))
            _ = try writer.query(.init(hours: 1), policy: .standard, cacheRoot: nil, now: now)
            _ = try writer.query(.init(hours: 1), policy: .standard, cacheRoot: nil, now: now)
        }

        let reader = try ObservabilityStore(directory: dir.path)
        recordDownloadSample(reader, clients: 2, jcds: nil, at: base.addingTimeInterval(20))
        let reply = try reader.query(.init(hours: 1), policy: .standard, cacheRoot: nil, now: now)
        let roundTrip = try JSONDecoder().decode(ObservationReply.self, from: JSONEncoder().encode(reply))
        let minute = try #require(roundTrip.snapshot?.downloadActivity)
        #expect(minute.intervalMinutes == 1)
        #expect(minute.points.map(\.clients) == [8, 4, 0, 0])
        #expect(minute.points.map(\.jcds) == [2, 6, nil, 0])
        #expect(minute.points.map(\.start) == [0, 60, 120, 240].map { base.addingTimeInterval($0) })

        let day = try reader.query(.init(hours: 24), policy: .standard, cacheRoot: nil, now: now)
        let history = try #require(day.snapshot?.downloadActivity)
        #expect(history.intervalMinutes == 15)
        #expect(history.points == [DownloadActivityInterval(start: base, clients: 8, jcds: 6)])

        let archived = try reader.query(.init(hours: 72), policy: .standard, cacheRoot: nil, now: now)
        #expect(archived.snapshot?.downloadActivity?.points.first?.clients == 40)
        reader.expire(retentionDays: 1, now: now)
        let expired = try reader.query(.init(hours: 72), policy: .standard, cacheRoot: nil, now: now)
        #expect(expired.snapshot?.downloadActivity?.points.first?.clients == 8)
    }

    @Test(arguments: [1, 24])
    func widgetAndOverviewUseTheSameChartSamples(hours: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-widget-chart-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ObservabilityStore(directory: directory.path)
        let base = Date(timeIntervalSince1970: 1_797_253_200)
        let early = base.addingTimeInterval(4 * 60)
        let late = base.addingTimeInterval(40 * 60)
        let now = base.addingTimeInterval(50 * 60)
        let link = LinkInterface(id: "en0", label: "Ethernet", megabitsPerSecond: 1_000)

        func request(at time: Date, origin: PackageOrigin) -> ObservedEvent {
            var event = ObservedEvent(time: time, kind: .request, level: .success, title: "Paket ausgeliefert")
            event.origin = origin
            event.subnet = "192.0.2.0/24"
            return event
        }

        // The writer can commit enqueued observations in more than one batch.
        func overview(afterRecording expectedRequests: Int) async throws -> ObservationSnapshot {
            let deadline = ContinuousClock.now + .seconds(2)
            while true {
                let reply = try store.query(.init(hours: hours), policy: .standard, cacheRoot: nil, now: now)
                let snapshot = try #require(reply.snapshot)
                if snapshot.requests == expectedRequests || ContinuousClock.now >= deadline {
                    try #require(snapshot.requests == expectedRequests)
                    return snapshot
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        store.record(request(at: early, origin: .local))
        store.record(request(at: late, origin: .shared))
        recordDownloadSample(store, clients: 2, jcds: 1, at: late)
        store.record(link, sample: LinkSample(time: early, receive: 240, send: 700))
        store.record(link, sample: LinkSample(time: late, receive: 320, send: 800))
        _ = try await overview(afterRecording: 2)
        let before = try store.widgetSnapshot(hours: hours, cacheRoot: nil, current: nil, now: now)
        #expect(before.requests == 2)

        store.record(request(at: late.addingTimeInterval(3), origin: .local))
        let after = try await overview(afterRecording: 3)
        let widget = try store.widgetSnapshot(hours: hours, cacheRoot: nil, current: nil, now: now)
        #expect(widget.demandIntervalMinutes == (hours == 1 ? 1 : 15))
        #expect(widget.demandIntervalMinutes == after.intervalMinutes)
        #expect(widget.demand == after.demand)
        #expect(widget.demand.filter { $0.requests > 0 }.map(\.requests) == [1, 2])
        #expect(widget.downloadActivity == after.downloadActivity)
        #expect(widget.subnets == after.subnets)
        #expect(widget.link == link)
        #expect(widget.linkSamples == after.linkSamples[link.id])
    }

    @Test func secondResolutionCapturesSubsecondTransfersAndPreservesMinuteRollups() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-chart-seconds-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ObservabilityStore(directory: directory.path)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let now = base.addingTimeInterval(3)

        store.updateDownloadCount(0, service: .gateway, at: base)
        store.updateDownloadCount(1, service: .gateway, at: base.addingTimeInterval(0.12))
        store.updateDownloadCount(2, service: .gateway, at: base.addingTimeInterval(0.18))
        store.updateDownloadCount(0, service: .gateway, at: base.addingTimeInterval(0.35))
        store.updateDownloadCount(1, service: .helper, at: base.addingTimeInterval(0.25))
        store.updateDownloadCount(0, service: .helper, at: base.addingTimeInterval(1.20))

        var started = ObservedEvent(time: base.addingTimeInterval(0.12), kind: .request, level: .success, title: "Started")
        started.startedDownload = true
        store.record(started)
        var completed = ObservedEvent(time: base.addingTimeInterval(0.35), kind: .request, level: .success, title: "Completed")
        completed.origin = .local
        store.record(completed)
        var upstream = ObservedEvent(time: base.addingTimeInterval(0.25), kind: .download, level: .success, title: "Upstream")
        upstream.startedDownload = true
        store.record(upstream)
        store.flushDownloadActivity(service: .gateway, at: now)
        store.flushDownloadActivity(service: .helper, at: now)

        let query = ObservationQuery(hours: nil, liveChartOffsetSeconds: 0)
        var live: LiveChartSnapshot?
        for _ in 0..<100 {
            live = try store.query(query, policy: .standard, cacheRoot: nil, now: now).liveCharts
            if live?.downloadActivity.points.last?.jcds == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshot = try #require(live)
        #expect(snapshot.interval.duration == 300)
        #expect(snapshot.downloadActivity.intervalSeconds == 1)
        #expect(snapshot.downloadActivity.points.map(\.clients) == [2, 0, 0])
        #expect(snapshot.downloadActivity.points.map(\.jcds) == [1, 1, 0])
        #expect(snapshot.demand.map(\.requests) == [1, 0, 0])
        #expect(snapshot.demand.map(\.cacheHits) == [1, 0, 0])
        #expect(snapshot.demand.map(\.downloads) == [1, 0, 0])

        let reopened = try ObservabilityStore(directory: directory.path)
        let past = try reopened.query(.init(hours: nil, liveChartOffsetSeconds: 300), policy: .standard,
                                      cacheRoot: nil, now: now.addingTimeInterval(300)).liveCharts
        #expect(past == snapshot)
        let expiredAt = base.addingTimeInterval(3_603)
        reopened.expire(retentionDays: 30, now: expiredAt)
        let history = try #require(reopened.query(.init(hours: 6), policy: .standard, cacheRoot: nil,
                                                   now: expiredAt).snapshot)
        #expect(history.requests == 1 && history.downloads == 1 && history.localHits == 1)
        #expect(history.downloadActivity?.points.first?.clients == 2)
        #expect(history.downloadActivity?.points.first?.jcds == 1)
        let canonical = try #require(realpath(directory.path, nil))
        defer { free(canonical) }
        let database = try TelemetryDatabase(path: String(cString: canonical) + "/Observability.sqlite3")
        for table in ["download_activity_seconds", "demand_seconds"] {
            let count = try database.statement("SELECT count(*) FROM \(table)")
            #expect(try count.step())
            #expect(count.int(0) == 0)
        }
    }

    @Test func dataServedUsesDeliveredBytesAndActualSource() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-served-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let store = try ObservabilityStore(directory: dir.path)

        let transfers: [(method: String, status: Int, origin: PackageOrigin, servedFrom: PackageOrigin?, bytes: Int64)] = [
            ("GET", 200, .local, .local, 40),
            ("GET", 200, .jcds, .jcds, 60),
            ("GET", 200, .shared, .shared, 13),
            ("GET", 206, .shared, .shared, 5),
            ("GET", 200, .shared, .local, 11),
            ("GET", 206, .jcds, nil, 7), // Historical range after publication
            ("GET", 416, .jcds, nil, 300),
            ("HEAD", 200, .local, .local, 500),
        ]
        for transfer in transfers {
            var event = ObservedEvent(time: now.addingTimeInterval(-5), kind: .request, level: .success, title: "Paket")
            event.method = transfer.method
            event.status = transfer.status
            event.origin = transfer.origin
            event.servedFrom = transfer.servedFrom
            event.bytes = transfer.bytes
            event.incomplete = transfer.servedFrom == .shared
            store.record(event)
        }
        var download = ObservedEvent(time: now.addingTimeInterval(-5), kind: .download, level: .success, title: "Download")
        download.bytes = 900
        download.status = 200
        store.record(download)

        _ = try store.query(.init(hours: 1), policy: .standard, cacheRoot: nil, now: now)
        let snapshot = try #require(try store.query(.init(hours: 1), policy: .standard, cacheRoot: nil, now: now).snapshot)
        let bytes = try #require(snapshot.servedData)
        #expect(bytes.total == 136)
        #expect(bytes.cache == 58)
        #expect(bytes.shared == 18)
        #expect(bytes.jcds == 60)
        #expect(bytes.downloadedFromJCDS == 900)
    }

    @Test func cacheSizeCountsPublishedPackagesAndExcludesPartialDownloads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-inventory-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheRoot = directory.appendingPathComponent("Cache").path
        let cache = try CacheStore(root: cacheRoot)
        for size in [20, 35] {
            let id = UUID()
            let package = try PackageSpec(name: "Package-\(size).pkg", length: Int64(size), sha3: String(repeating: "a", count: 128))
            let file = try cache.createPart(id)
            try file.write(contentsOf: Data(repeating: 0, count: size))
            try file.close()
            try cache.publish(id, as: package)
        }
        let partial = try cache.createPart(UUID())
        try partial.write(contentsOf: Data(repeating: 0, count: 10))
        try partial.close()

        let store = try ObservabilityStore(directory: directory.path)
        let result = try store.query(.init(hours: 1), policy: .standard, cacheRoot: cacheRoot)
        let snapshot = try #require(result.snapshot)
        #expect(snapshot.cachedPackages == 2)
        #expect(snapshot.cachedPackageBytes == 55)
        let noInventory = try store.query(.init(hours: 1), policy: .standard, cacheRoot: nil)
        #expect(noInventory.snapshot?.cachedPackageBytes == nil)
    }

    @Test func networkSaturationNeedsOneDirectionAboveThresholdForSixtySeconds() throws {
        var sampler = NetworkSampler()
        let link = LinkInterface(id: "en0", label: "Ethernet", megabitsPerSecond: 1_000)
        let tick = ContinuousClock.now
        let time = Date()
        var episodes: [LinkIncident] = []
        for step in 0...12 {
            let report = NetworkCounters(interface: link, received: UInt64(step) * 560_000_000,
                                         sent: UInt64(step) * 80_000_000)
            sampler.ingest([report], at: time.addingTimeInterval(Double(step * 5)), tick: tick + .seconds(step * 5),
                           reading: { _, _ in }, incident: { episodes.append($0) })
        }
        let incident = try #require(episodes.first)
        #expect(episodes.count == 1 && incident.duration == 60)
        #expect(incident.direction == .rx && incident.peak == 896)
        #expect(InterfaceTelemetry.ethernetMegabits(media: "10Gbase-T") == 10_000)
        #expect(InterfaceTelemetry.ethernetMegabits(media: "autoselect") == nil)
    }

    @Test func socketAddressesUsePrefixesAndOnlyDebugRetainsFullIP() {
        #expect(PackageTelemetry.networkAddress("192.0.2.21")?.subnet == "192.0.2.0/24")
        #expect(PackageTelemetry.networkAddress("2001:db8:12::22")?.subnet == "2001:db8:12::/64")
        #expect(PackageTelemetry.networkAddress("::ffff:127.0.0.1")?.subnet == "Lokal")
        #expect(CachePreferences.preferenceValue(kCFBooleanTrue, as: .boolean) == .boolean(true))
        #expect(CachePreferences.preferenceValue(1 as NSNumber, as: .boolean) == nil)
        let request = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/packages/test.pkg",
                                     headers: ["X-Forwarded-For": "192.0.2.99", "Range": "bytes=0-15"])
        let off = PackageTelemetry(filename: "test.pkg", request: request, peer: "192.0.2.21", debug: false)
        #expect(off.clientIP == nil)
        #expect(off.subnet == "192.0.2.0/24")
        let on = PackageTelemetry(filename: "test.pkg", request: request, peer: "192.0.2.21", debug: true)
        #expect(on.clientIP == "192.0.2.21")
        #expect(on.range == "bytes=0-15")
        #expect(CachePressure(evictionAge: 86_400, evicted: true).percent == 60)
        #expect(CachePressure(evicted: true).percent == 20)
        #expect(CachePressure(rejectedForSpace: true).percent == 100)
    }
}
