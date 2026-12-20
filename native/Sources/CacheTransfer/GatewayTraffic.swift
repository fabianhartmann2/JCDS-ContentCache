import Foundation
import NIOHTTP1
import PlatformIPC
import Synchronization

/// The public version-1 metrics rollup and the protected request journal share
/// the same transport measurement.
final class GatewayTraffic: Sendable {
    private struct State {
        var live = TrafficCounters()
        var activeDownloads = 0
        var window = TrafficCounters()
        var buckets: [Date: TrafficBucket] = [:]
        var windowStart: Date
    }

    private static let bucketLength: TimeInterval = 300
    private let startedAt: Date
    private let state: Mutex<State>
    private let observations: ObservabilityStore?
    private let readDebug: @Sendable () -> Bool

    init(startedAt: Date = .now, observations: ObservabilityStore? = nil, readDebug: @escaping @Sendable () -> Bool = { false }) {
        self.startedAt = startedAt
        self.observations = observations
        self.readDebug = readDebug
        state = Mutex(State(windowStart: startedAt))
    }

    func response(for request: HTTPRequestHead, peer: String? = nil) -> MeasuredResponse? {
        guard let filename = try? PackagePath.filename(from: request.uri) else { return nil }
        let package = observations.map { _ in
            PackageTelemetry(filename: filename, request: request, peer: peer, debug: readDebug())
        }
        return MeasuredResponse(headOnly: request.method == .HEAD, hasRange: request.headers["Range"].contains { !$0.isEmpty },
                                package: package, onTransferStart: { [self] result in
            guard let observations, let package else { return }
            observations.record(package.startEvent(result: result, debug: package.clientIP != nil && readDebug()))
        }, onDownloadChange: { [self] delta in
            state.withLock {
                $0.activeDownloads += delta
                observations?.updateDownloadCount($0.activeDownloads, service: .gateway)
            }
        })
    }

    func record(_ response: MeasuredResponse, at now: Date = .now) {
        response.finishDownload()
        let result = response.result
        guard !result.excluded else { return }
        if let observations, let package = response.package {
            observations.record(package.event(result: result, at: now, debug: package.clientIP != nil && readDebug()))
        }
        let bucketStart = Date(timeIntervalSinceReferenceDate:
            floor(now.timeIntervalSinceReferenceDate / Self.bucketLength) * Self.bucketLength)
        state.withLock { state in
            state.live.record(result)
            state.window.record(result)
            var bucket = state.buckets[bucketStart, default: TrafficBucket(start: bucketStart)]
            bucket.requests += 1
            if result.source == .local { bucket.localHits += 1 }
            if result.failed { bucket.failures += 1 }
            state.buckets[bucketStart] = bucket
            if state.buckets.count > 289 {
                state.buckets.removeValue(forKey: state.buckets.keys.min() ?? bucketStart)
            }
        }
    }

    func live(at now: Date = .now) -> GatewayTrafficStatus {
        state.withLock { state in
            let cutoff = now.addingTimeInterval(-86_400 - Self.bucketLength)
            return GatewayTrafficStatus(startedAt: startedAt, observedAt: now, totals: state.live,
                                        history: state.buckets.values.filter { $0.start > cutoff }.sorted { $0.start < $1.start },
                                        activeDownloads: state.activeDownloads)
        }
    }

    func takeWindow(at now: Date) -> MetricsSnapshot.Traffic {
        state.withLock { state in
            let interval = max(0, Int64(now.timeIntervalSince(state.windowStart)))
            let result = MetricsSnapshot.Traffic(windowSeconds: interval, counters: state.window)
            state.window = TrafficCounters()
            state.windowStart = now
            return result
        }
    }
}

final class MeasuredResponse: Sendable {
    struct Result: Sendable {
        var status = 499
        var excluded = false
        var source: PackageSource?
        var bytes: Int64 = 0
        var headWritten = false
        var endWritten = false
        var expectedBytes: Int64?
        var seconds = 0.0
        var ranged = false
        var telemetrySource: PackageSource?
        var flight: UUID?
        var upstreamMilliseconds: Int?
        var upstreamStatus: Int?
        var contentRange: String?
        // A client can close after receiving the last advertised byte, before
        // the transport flushes the end marker for a fixed-length response.
        var complete: Bool { headWritten && (expectedBytes.map { $0 == bytes } ?? endWritten) }
        var failed: Bool { status >= 400 || !complete }
    }

    private let started = ContinuousClock.now
    private struct State {
        var result: Result
        var download: Download = .waiting
    }

    private enum Download {
        case waiting, active, finished
    }

    private let state: Mutex<State>
    private let headOnly: Bool
    private let onTransferStart: @Sendable (Result) -> Void
    private let onDownloadChange: @Sendable (Int) -> Void
    let package: PackageTelemetry?

    init(headOnly: Bool, hasRange: Bool, package: PackageTelemetry? = nil,
         onTransferStart: @escaping @Sendable (Result) -> Void = { _ in },
         onDownloadChange: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.headOnly = headOnly
        self.package = package
        self.onTransferStart = onTransferStart
        self.onDownloadChange = onDownloadChange
        state = Mutex(State(result: Result(ranged: hasRange)))
    }

    var result: Result {
        let time = started.duration(to: .now).components
        return state.withLock {
            var value = $0.result
            value.seconds = Double(time.seconds) + Double(time.attoseconds) / 1e18
            return value
        }
    }

    func excludeFromPackageMetrics() { state.withLock { $0.result.excluded = true } }

    func starting(_ part: HTTPServerResponsePart) {
        guard case .head(let head) = part else { return }
        state.withLock {
            $0.result.status = Int(head.status.code)
            $0.result.source = head.headers.first(name: "X-Package-Source").flatMap(PackageSource.init(rawValue:))
            $0.result.expectedBytes = headOnly ? 0 : head.headers.first(name: "Content-Length").flatMap(Int64.init)
            $0.result.contentRange = PackageTelemetry.safeRange(head.headers.first(name: "Content-Range"))
            guard $0.download == .waiting, $0.result.source != nil, ($0.result.status == 200 || $0.result.status == 206),
                  ($0.result.expectedBytes ?? 0) > 0 else { return }
            $0.download = .active
            onDownloadChange(1)
        }
    }

    func finishDownload() {
        state.withLock {
            if $0.download == .active { onDownloadChange(-1) }
            $0.download = .finished
        }
    }

    func recordUpstream(_ status: Int, started: ContinuousClock.Instant, flight: UUID? = nil, source: PackageSource? = nil) {
        guard package != nil else { return }
        let duration = started.duration(to: .now).components
        state.withLock {
            $0.result.upstreamStatus = status
            $0.result.upstreamMilliseconds = Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
            $0.result.flight = flight
            $0.result.telemetrySource = source
        }
    }

    func written(_ part: HTTPServerResponsePart) {
        switch part {
        case .body(let body): state.withLock { $0.result.bytes += Int64(body.readableBytes) }
        case .end: state.withLock { $0.result.endWritten = true }
        case .head:
            let firstHead = state.withLock { state -> Result? in
                guard !state.result.headWritten else { return nil }
                state.result.headWritten = true
                return state.download == .active ? state.result : nil
            }
            if let firstHead { onTransferStart(firstHead) }
        }
    }
}

private extension TrafficCounters {
    mutating func record(_ response: MeasuredResponse.Result) {
        requests += 1
        bytesServed += response.bytes
        requestSecondsTotal += response.seconds
        requestSecondsMax = max(requestSecondsMax, response.seconds)
        switch response.source {
        case .local: localHits += 1
        case .upstream:
            jcdsFills += 1
            bytesDownloaded += response.bytes
        case .inFlight: inflightFollowers += 1
        case nil: break
        }
        switch response.status {
        case 200..<300: status2xx += 1
        case 400..<500: status4xx += 1
        case 500...: status5xx += 1
        default: break
        }
        if response.ranged { rangeRequests += 1 }
        if response.failed { failures += 1 }
    }
}
