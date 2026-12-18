import Foundation
import NIOCore
import NIOHTTP1
import PlatformIPC
import Synchronization
import Testing
@testable import CacheTransfer

struct GatewayMetricsTests {
    @Test(arguments: ["/packages", "/packages/", "/Packages", "/Packages/", "/packages/?probe=1",
                      "/packages/%2F", "/packages/nested/fixture.pkg"])
    func invalidPackagePathsAreExcludedFromTraffic(_ path: String) {
        let traffic = GatewayTraffic()
        let request = HTTPRequestHead(version: .http1_1, method: .GET, uri: path)
        #expect(traffic.response(for: request) == nil)
    }

    @Test func packageTrafficCountsTransportResultsAndKeepsHistoryAcrossReports() throws {
        let start = Date(timeIntervalSinceReferenceDate: 6_000)
        let traffic = GatewayTraffic(startedAt: start)

        func record(_ path: String = "/packages/fixture.pkg", status: HTTPResponseStatus, source: String? = nil,
                    bytes: Int = 0, ranged: Bool = false, complete: Bool = true) throws {
            let request = HTTPRequestHead(version: .http1_1, method: .GET, uri: path,
                                          headers: ranged ? ["Range": "bytes=0-3"] : [:])
            let measurement = try #require(traffic.response(for: request))
            let head = HTTPResponseHead(version: .http1_1, status: status,
                                        headers: source.map { ["X-Package-Source": $0] } ?? [:])
            measurement.starting(.head(head))
            measurement.written(.head(head))
            measurement.written(.body(.byteBuffer(ByteBuffer(repeating: 1, count: bytes))))
            if complete { measurement.written(.end(nil)) }
            traffic.record(measurement, at: start.addingTimeInterval(5))
        }

        #expect(traffic.response(for: HTTPRequestHead(version: .http1_1, method: .GET, uri: "/metrics")) == nil)
        try record("/Packages/fixture.pkg", status: .ok, source: "JCDS", bytes: 8)
        try record(status: .partialContent, source: "LOCAL", bytes: 4, ranged: true)
        try record(status: .ok, source: "INFLIGHT", bytes: 2, complete: false)
        try record(status: .notFound)
        try record(status: .badGateway)

        let window = traffic.takeWindow(at: start.addingTimeInterval(60))
        #expect(window.windowSeconds == 60)
        #expect(window.counters.requests == 5)
        #expect(window.counters.localHits == 1)
        #expect(window.counters.jcdsFills == 1)
        #expect(window.counters.inflightFollowers == 1)
        #expect(window.counters.hitRatio == 0.2)
        #expect(window.counters.bytesServed == 14)
        #expect(window.counters.bytesDownloaded == 8)
        #expect(window.counters.rangeRequests == 1)
        #expect(window.counters.status2xx == 3)
        #expect(window.counters.status4xx == 1)
        #expect(window.counters.status5xx == 1)
        #expect(window.counters.failures == 3)
        #expect(traffic.takeWindow(at: start.addingTimeInterval(120)).counters.requests == 0)
        let live = traffic.live(at: start.addingTimeInterval(120))
        #expect(live.totals.requests == 5)
        let bucket = try #require(live.history.first)
        #expect(bucket.requests == 5 && bucket.localHits == 1 && bucket.failures == 3)
        #expect(traffic.live(at: start.addingTimeInterval(87_000)).history.isEmpty)
    }

    @Test func countsOnlyOpenClientDownloadsAndDropsAbortedTransfers() throws {
        let traffic = GatewayTraffic()
        func response(_ method: HTTPMethod) throws -> MeasuredResponse {
            try #require(traffic.response(for: .init(version: .http1_1, method: method, uri: "/packages/Example.pkg")))
        }
        func head(_ status: HTTPResponseStatus, source: String) -> HTTPServerResponsePart {
            .head(.init(version: .http1_1, status: status, headers: ["Content-Length": "4", "X-Package-Source": source]))
        }
        let leader = try response(.GET)
        let follower = try response(.GET)
        let range = try response(.GET)
        let headOnly = try response(.HEAD)
        let failedRequest = try response(.GET)
        #expect(traffic.live().activeDownloads == 0)
        headOnly.starting(head(.ok, source: "LOCAL"))
        failedRequest.starting(head(.badGateway, source: "JCDS"))
        traffic.record(headOnly)
        traffic.record(failedRequest)
        #expect(traffic.live().activeDownloads == 0)

        leader.starting(head(.ok, source: "JCDS"))
        follower.starting(head(.ok, source: "INFLIGHT"))
        range.starting(head(.partialContent, source: "LOCAL"))
        #expect(traffic.live().activeDownloads == 3)
        _ = traffic.takeWindow(at: .now)
        #expect(traffic.live().activeDownloads == 3)

        follower.finishDownload() // The connection closes while the handler still waits for data.
        #expect(traffic.live().activeDownloads == 2)
        traffic.record(follower)
        #expect(traffic.live().activeDownloads == 2)
        traffic.record(range)
        traffic.record(leader)
        #expect(traffic.live().activeDownloads == 0)

        let disconnected = try response(.GET)
        disconnected.finishDownload()
        disconnected.starting(head(.ok, source: "LOCAL"))
        #expect(traffic.live().activeDownloads == 0)
    }

    @Test func transferStartsAppearBeforeCompletionWithoutCountingExtraRequests() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-transfer-events-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let observations = try ObservabilityStore(directory: directory.path)
        let traffic = GatewayTraffic(observations: observations, readDebug: { true })
        let request = ObservationQuery(hours: 1, eventsOnly: true, kind: .request)
        let baseline = try observations.query(request, policy: .standard, cacheRoot: nil)
        let cursor = ObservationQuery(hours: 1, eventsOnly: true, kind: .request, afterEventSequence: baseline.eventSequence)
        let get = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/packages/fixture.pkg")
        let measurement = try #require(traffic.response(for: get, peer: "192.0.2.18"))
        let head = HTTPServerResponsePart.head(.init(version: .http1_1, status: .ok, headers: [
            "Content-Length": "4", "X-Package-Source": "LOCAL"
        ]))

        measurement.starting(head)
        #expect(try observations.query(cursor, policy: .standard, cacheRoot: nil).events.isEmpty)
        measurement.written(head)
        measurement.written(head)
        let starts = try observations.query(cursor, policy: .standard, cacheRoot: nil)
        let event = try #require(starts.events.first)
        #expect(starts.events.count == 1)
        #expect(event.startedDownload)
        #expect(event.title == "Paketübertragung gestartet")
        #expect(event.filename == "fixture.pkg")
        #expect(event.servedFrom == .local)
        #expect(event.subnet == "192.0.2.0/24")
        #expect(event.clientIP == nil && event.bytes == nil && event.milliseconds == nil)
        let before = try observations.widgetSnapshot(hours: 1, cacheRoot: nil, current: nil)
        #expect(before.requests == 0 && before.subnets.isEmpty)

        measurement.written(.body(.byteBuffer(ByteBuffer(repeating: 1, count: 4))))
        measurement.written(.end(nil))
        traffic.record(measurement)
        let completionCursor = ObservationQuery(hours: 1, eventsOnly: true, kind: .request,
                                                afterEventSequence: starts.eventSequence)
        let completed = try observations.query(completionCursor, policy: .standard, cacheRoot: nil).events
        #expect(completed.count == 1)
        #expect(completed.first.map { $0.id + "-start" } == event.id)
        let after = try observations.widgetSnapshot(hours: 1, cacheRoot: nil, current: nil)
        #expect(after.requests == 1 && after.cacheHits == 1 && after.dataServed == 4)
        #expect(after.subnets.first?.requests == 1)
        #expect(try observations.query(.init(hours: 1), policy: .standard, cacheRoot: nil).snapshot?.requests == 1)

        var headOnly = get
        headOnly.method = .HEAD
        let metadata = try #require(traffic.response(for: headOnly))
        metadata.starting(head)
        metadata.written(head)
        let rejected = try #require(traffic.response(for: get))
        let failure = HTTPServerResponsePart.head(.init(version: .http1_1, status: .notFound, headers: ["Content-Length": "0"]))
        rejected.starting(failure)
        rejected.written(failure)
        #expect(try observations.query(request, policy: .standard, cacheRoot: nil).events.filter(\.startedDownload).count == 1)
    }

    @Test func closingAfterReceivingTheAdvertisedResponseIsNotAFailure() {
        let responseHead = HTTPServerResponsePart.head(
            HTTPResponseHead(version: .http1_1, status: .ok, headers: ["Content-Length": "4"]))
        let headOnly = MeasuredResponse(headOnly: true, hasRange: false)
        let download = MeasuredResponse(headOnly: false, hasRange: false)
        for response in [headOnly, download] {
            response.starting(responseHead)
            #expect(response.result.failed)
            response.written(responseHead)
        }
        #expect(!headOnly.result.failed)
        #expect(download.result.failed)
        download.written(.body(.byteBuffer(ByteBuffer(repeating: 1, count: 3))))
        #expect(download.result.failed)
        download.written(.body(.byteBuffer(ByteBuffer(repeating: 1, count: 1))))
        #expect(!download.result.failed)
    }

    @Test func publishesVersionOneSchemaWithStableInstanceAndImmutableReport() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-metrics-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CacheStore(root: directory.path)
        let package = try PackageSpec(name: "fixture.pkg", length: 3, sha3: String(repeating: "f", count: 128))
        let id = UUID()
        let file = try store.createPart(id)
        try file.write(contentsOf: Data([1, 2, 3]))
        try file.close()
        try store.publish(id, as: package)
        let status = CacheOperationalStatus(tls: false, availableBytes: 1_024, minimumFreeBytes: 1, helper: nil)
        let policy = Mutex(MetricsInventoryPolicy.standard)
        let metrics = GatewayMetrics(store: store, identityDirectory: nil, address: "127.0.0.1", certificate: nil,
                                     readInventoryPolicy: { policy.withLock { $0 } })
        #expect(metrics.report == nil)
        let cleanup = CleanupMetrics()
        metrics.collect(status: status, cleanup: cleanup, sequence: 1, inventoryPolicy: .standard)
        let first = try #require(metrics.report)
        let payload = try #require(try JSONSerialization.jsonObject(with: first.body) as? [String: Any])
        #expect(Set(payload.keys) == ["schema_version", "event_id", "sequence", "observed_at", "instance",
                                    "health", "tls", "storage", "cache", "traffic", "cleanup", "reporter"])
        #expect(payload["schema_version"] as? Int == 1)
        #expect(payload["event_id"] as? String == first.eventID)
        #expect((payload["tls"] as? [String: Any])?["expiry_status"] as? String == "unknown")
        let inventory = try #require(payload["cache"] as? [String: Any])
        #expect(inventory["package_count"] as? Int == 1)
        #expect(inventory["package_bytes"] as? Int == 3)
        #expect(inventory["index_entries"] as? Int == 1)
        #expect(inventory["unindexed_entries"] as? Int == 0)
        #expect(inventory["packages"] == nil)
        let traffic = try #require(payload["traffic"] as? [String: Any])
        #expect(Set(traffic.keys) == ["window_seconds", "requests", "local_hits", "jcds_fills", "inflight_followers",
                                    "hit_ratio", "bytes_served", "bytes_downloaded", "request_seconds_total",
                                    "request_seconds_average", "request_seconds_max", "status_2xx", "status_4xx",
                                    "status_5xx", "range_requests", "failures"])
        #expect(metrics.report?.body == first.body)

        let instance = try #require(payload["instance"] as? [String: Any])
        let persisted = try store.metricsInstanceID(directory: store.root)
        #expect(instance["uuid"] as? String == persisted.uuidString.lowercased())
        let full = MetricsInventoryPolicy(mode: .full, itemLimit: 1)
        policy.withLock { $0 = full }
        #expect(metrics.report == nil)
        metrics.collect(status: status, cleanup: cleanup, sequence: 2, inventoryPolicy: full)
        let detailed = try #require(metrics.report)
        #expect(detailed.eventID != first.eventID)
        let decoded = try #require(try JSONSerialization.jsonObject(with: detailed.body) as? [String: Any])
        let cache = try #require(decoded["cache"] as? [String: Any])
        let entries = try #require(cache["packages"] as? [[String: Any]])
        #expect(cache["inventory_mode"] as? String == "full")
        #expect(cache["inventory_returned"] as? Int == 1)
        #expect(entries.first?["filename"] as? String == "fixture.pkg")
        #expect(entries.first?["size_bytes"] as? Int == 3)
        #expect(entries.first?["last_access_at"] as? String != nil)
        #expect(Set(try #require(entries.first).keys) == ["filename", "size_bytes", "last_access_at"])

        policy.withLock { $0 = .standard }
        #expect(metrics.report == nil)
        metrics.collect(status: status, cleanup: cleanup, sequence: 3, inventoryPolicy: .standard)
        #expect(metrics.report != nil)
        #expect(metrics.report?.body.range(of: Data("fixture.pkg".utf8)) == nil)
    }

    @Test func fullInventoryListsOnlyCurrentIndexedPackagesAndReportsTruncation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-inventory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CacheStore(root: directory.path)
        for name in ["Zulu.pkg", "Alpha.pkg", "Superseded.pkg", "Incomplete.pkg"] {
            let package = try PackageSpec(name: name, length: 3, sha3: String(repeating: "f", count: 128))
            let id = UUID()
            let file = try store.createPart(id)
            try file.write(contentsOf: Data(name == "Incomplete.pkg" ? [1, 2] : [1, 2, 3]))
            try file.close()
            try store.publish(id, as: package)
        }
        try FileManager.default.removeItem(at: directory.appendingPathComponent("index/\(PackageSpec.nameKey("Superseded.pkg")).json"))
        let result = try store.metricsInventory(policy: .init(mode: .full, itemLimit: 1))
        #expect(result.packageCount == 4)
        #expect(result.unindexedEntries == 1)
        #expect(result.packages?.map(\.filename) == ["Alpha.pkg"])
        #expect(result.inventoryTotal == 2)
        #expect(result.inventoryReturned == 1)
        #expect(result.inventoryTruncated == true)

        let aggregate = try store.metricsInventory(policy: .standard)
        #expect(aggregate.packageCount == 4)
        #expect(aggregate.packages == nil)
        let none = try store.metricsInventory(policy: .init(mode: .none, itemLimit: 1))
        #expect(none.inventoryMode == "none")
        #expect(none.packages == nil && none.inventoryTotal == nil)
    }

}
