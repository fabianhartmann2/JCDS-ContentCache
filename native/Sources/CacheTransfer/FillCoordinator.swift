import CryptoKit
import Foundation
import OSLog
import PlatformIPC

enum PackageSource: String, Sendable {
    case upstream = "JCDS"
    case inFlight = "INFLIGHT"
    case local = "LOCAL"
}

enum FillResult: Sendable {
    case accepted(PackageSpec, UUID, PackageSource)
    case local(PackageSpec)
    case busy
    case insufficientStorage
    case missing
    case upstreamError
    case upstreamTimeout
}

typealias PackageResolver = @Sendable (String) async throws -> ResolvedPackage?

actor FillCoordinator {
    let store: CacheStore
    private let staticCatalog: [String: PackageSpec]?
    private let resolve: PackageResolver
    private let policy: CachePolicy
    private let observations: ObservabilityStore?
    private var fillLimit: Int
    private enum Flight {
        case resolving(Task<FillResult, Error>)
        case streaming(PackageSpec, UUID)
    }
    private var active: [String: Flight] = [:]
    private var activeDownloads = 0
    private typealias Admission = (task: Task<FillResult, Error>, first: Bool)

    private struct Waiter {
        let id: UUID
        let started: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let timer: Task<Void, Never>
        let continuation: CheckedContinuation<Admission?, Never>
    }

    private struct Pending {
        let name: String
        var waiters: [Waiter]
    }

    private var pending: [Pending] = []
    private var queuePeak = 0
    private var queueTimeouts = 0
    private var queueRejections = 0
    private var queueAdmissions = 0
    private var queueWaitMilliseconds = 0.0
    private var storageRejections = 0
    private var cleanup = CleanupMetrics()
    private var completed = 0
    private var failed = 0

    init(store: CacheStore, staticCatalog: [String: PackageSpec]?, policy: CachePolicy,
         observations: ObservabilityStore? = nil, resolve: @escaping PackageResolver) {
        self.store = store
        self.staticCatalog = staticCatalog
        self.policy = policy
        self.observations = observations
        fillLimit = policy.maxConcurrentFills
        self.resolve = resolve
    }

    private let sessionID = UUID()

    func metrics() -> FillMetrics {
        return FillMetrics(active: active.count, queued: pending.count, queuePeak: queuePeak, queueTimeouts: queueTimeouts,
                    queueRejections: queueRejections, queueAdmissions: queueAdmissions,
                    queueWaitMilliseconds: queueWaitMilliseconds, storageRejections: storageRejections,
                    completed: completed, failed: failed, maxConcurrentFills: fillLimit, sessionID: sessionID, cleanup: cleanup,
                    activeDownloads: activeDownloads)
    }

    func applyFillLimit(_ value: Int) {
        guard value != fillLimit else { return }
        fillLimit = value
        admitWaiters()
    }

    func request(_ name: String) async throws -> FillResult {
        if let staticCatalog, staticCatalog[name] == nil { return .missing }
        if let expected = staticCatalog?[name] {
            if let file = try store.openFinal(expected) {
                try file.close()
                return .local(expected)
            }
        } else if let (metadata, file) = try store.openCached(name: name) {
            try file.close()
            return .local(metadata)
        }
        if let flight = active[name] {
            switch flight {
            case .resolving(let task):
                return try await result(for: (task, false))
            case .streaming(let package, let id):
                if try store.isPresent(id) { return .accepted(package, id, .inFlight) }
                if let published = try store.openFinal(package) {
                    try published.close()
                    return .local(package)
                }
                release(name)
            }
        }
        if active.count < fillLimit { return try await start(name).value }
        guard let admission = await waitForSlot(name) else { return .busy }
        return try await result(for: admission)
    }

    private func start(_ name: String) -> Task<FillResult, Error> {
        let work = Task { try await prepare(name: name) }
        active[name] = .resolving(work)
        return work
    }

    private func result(for admission: Admission) async throws -> FillResult {
        let fill = try await admission.task.value
        if !admission.first, case .accepted(let package, let id, _) = fill {
            return .accepted(package, id, .inFlight)
        }
        return fill
    }

    private func waitForSlot(_ name: String) async -> Admission? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                let position = pending.firstIndex { $0.name == name }
                if position == nil, policy.fillQueueMaxLength > 0, pending.count >= policy.fillQueueMaxLength {
                    queueRejections += 1
                    continuation.resume(returning: nil)
                    return
                }
                let started = ContinuousClock.now
                let deadline = started + .seconds(policy.fillQueueTimeoutSeconds)
                let timer = Task {
                    do { try await Task.sleep(until: deadline, clock: .continuous) }
                    catch { return }
                    removeWaiter(name, id: id, timedOut: true)
                }
                let waiter = Waiter(id: id, started: started, deadline: deadline, timer: timer, continuation: continuation)
                if let position {
                    pending[position].waiters.append(waiter)
                } else {
                    pending.append(Pending(name: name, waiters: [waiter]))
                    queuePeak = max(queuePeak, pending.count)
                }
            }
        } onCancel: {
            Task { await self.removeWaiter(name, id: id, timedOut: false) }
        }
    }

    private func removeWaiter(_ name: String, id: UUID, timedOut: Bool) {
        guard let position = pending.firstIndex(where: { $0.name == name }),
              let index = pending[position].waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = pending[position].waiters.remove(at: index)
        if pending[position].waiters.isEmpty { pending.remove(at: position) }
        if timedOut { queueTimeouts += 1 }
        waiter.timer.cancel()
        waiter.continuation.resume(returning: nil)
    }

    private func release(_ name: String) {
        if case .streaming? = active.removeValue(forKey: name) {
            activeDownloads -= 1
            observations?.updateDownloadCount(activeDownloads, service: .helper)
        }
        admitWaiters()
    }

    private func admitWaiters() {
        while active.count < fillLimit, !pending.isEmpty {
            let next = pending.removeFirst()
            var task: Task<FillResult, Error>?
            for waiter in next.waiters {
                waiter.timer.cancel()
                if waiter.deadline <= .now {
                    queueTimeouts += 1
                    waiter.continuation.resume(returning: nil)
                } else {
                    let wait = (ContinuousClock.now - waiter.started).components
                    queueAdmissions += 1
                    queueWaitMilliseconds += Double(wait.seconds) * 1_000 + Double(wait.attoseconds) / 1e15
                    let work = task ?? start(next.name)
                    waiter.continuation.resume(returning: (work, task == nil))
                    task = work
                }
            }
        }
    }

    private func prepare(name: String) async throws -> FillResult {
        do {
            guard let object = try await resolve(name) else {
                release(name)
                return .missing
            }
            let package = object.spec
            if let file = try store.openFinal(package) {
                try file.close()
                try store.recordPublication(package)
                release(name)
                return .local(package)
            }
            var reservations: [UUID: PackageSpec] = [:]
            for case .streaming(let metadata, let id) in active.values { reservations[id] = metadata }
            guard try store.makeRoom(for: package.length, reservations: reservations, policy: policy, cleanup: &cleanup,
                                     onEviction: { bytes, age in
                let pressure = CachePressure(evictionAge: age, evicted: true)
                var event = ObservedEvent(kind: .storage, level: .warning, title: "Cache-Paket verdrängt")
                event.bytes = bytes
                event.pressure = pressure.percent
                event.note = pressure.explanation
                self.observations?.record(event)
            }) else {
                storageRejections += 1
                var event = ObservedEvent(kind: .storage, level: .error, title: "Anfrage wegen Platzmangel abgelehnt")
                event.filename = name
                event.status = 507
                event.pressure = CachePressure(rejectedForSpace: true).percent
                observations?.record(event)
                release(name)
                return .insufficientStorage
            }
            let id = UUID()
            let file = try store.createPart(id)
            active[name] = .streaming(package, id)
            activeDownloads += 1
            observations?.updateDownloadCount(activeDownloads, service: .helper)
            let started = ContinuousClock.now
            let fill = UpstreamFill(object: object, id: id, file: file, store: store) { [self] failure, count, upstreamStatus in
                Task { await finish(name, id: id, started: started, failure: failure, bytes: count, upstreamStatus: upstreamStatus) }
            }
            var event = ObservedEvent(id: id.uuidString.lowercased(), kind: .download, level: .success,
                                      title: "JCDS-Download gestartet")
            event.filename = name
            event.origin = .jcds
            event.startedDownload = true
            observations?.record(event)
            fill.start()
            return .accepted(package, id, .upstream)
        } catch {
            failed += 1
            var event = ObservedEvent(kind: .download, level: .error, title: "JCDS-Fill konnte nicht gestartet werden")
            event.filename = name
            event.note = "Paketauflösung oder Cache-Zugriff fehlgeschlagen."
            observations?.record(event)
            release(name)
            throw error
        }
    }

    private func finish(_ name: String, id: UUID, started: ContinuousClock.Instant, failure: UpstreamTransferFailure?,
                        bytes: Int64, upstreamStatus: Int?) {
        let verified = failure == nil
        if verified { completed += 1 } else { failed += 1 }
        let duration = started.duration(to: .now).components
        var event = ObservedEvent(kind: .download, level: verified ? .success : .error,
                                  title: verified ? "JCDS-Download verifiziert" : "JCDS-Download nicht veröffentlicht")
        event.filename = name
        event.correlation = id.uuidString.lowercased()
        event.bytes = bytes
        event.origin = .jcds
        event.milliseconds = Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
        event.upstreamStatus = upstreamStatus
        event.upstreamFailure = failure
        event.incomplete = !verified
        observations?.record(event)
        if case .streaming(_, let activeID)? = active[name], activeID == id {
            release(name)
        }
    }
}

// Mutable state is confined to the URLSession's serial delegate queue after start().
private final class UpstreamFill: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let package: PackageSpec
    private let upstream: URL
    private let id: UUID
    private let file: FileHandle
    private let store: CacheStore
    private let onComplete: @Sendable (UpstreamTransferFailure?, Int64, Int?) -> Void
    private let logger = Logger(subsystem: "ch.appfruit.jcds-cache.platform", category: "fill")
    private var written: Int64 = 0
    private var received: Int64 = 0
    private var upstreamStatus: Int?
    private var digest = SHA3_512()
    private var rejection: UpstreamTransferFailure?

    init(object: ResolvedPackage, id: UUID, file: FileHandle, store: CacheStore,
         onComplete: @escaping @Sendable (UpstreamTransferFailure?, Int64, Int?) -> Void) {
        package = object.spec
        upstream = object.upstream
        self.id = id
        self.file = file
        self.store = store
        self.onComplete = onComplete
    }

    func start() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3_600
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        var request = URLRequest(url: upstream, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        session.dataTask(with: request).resume()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        upstreamStatus = (response as? HTTPURLResponse)?.statusCode
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            rejection = upstreamStatus == nil ? .connection : .http
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength < 0 || response.expectedContentLength == package.length,
              (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity" else {
            rejection = .verification
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        received += Int64(data.count)
        guard rejection == nil else { return }
        guard data.count <= package.length - written else {
            rejection = .verification
            dataTask.cancel()
            return
        }
        do {
            try file.write(contentsOf: data)
            digest.update(data: data)
            written += Int64(data.count)
        } catch {
            rejection = .storage
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let failure = finishTransfer(error: error)
        if failure == nil {
            logger.notice("Verified package published")
        } else {
            store.discard(id)
            logger.error("Package fill failed; temporary file discarded")
        }
        try? file.close()
        onComplete(failure, received, upstreamStatus)
        session.finishTasksAndInvalidate()
    }

    private func finishTransfer(error: (any Error)?) -> UpstreamTransferFailure? {
        if let rejection { return rejection }
        if let error { return (error as? URLError)?.code == .timedOut ? .timeout : .connection }
        guard written == package.length, hex(digest.finalize()) == package.sha3 else { return .verification }
        do {
            try file.synchronize()
            try store.publish(id, as: package)
            return nil
        } catch {
            return .storage
        }
    }
}
