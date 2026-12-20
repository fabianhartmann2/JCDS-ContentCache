import Darwin
import Foundation
import OSLog
import PlatformIPC
import Synchronization

/// One serial SQLite connection per daemon. The two processes share a
/// root-only WAL database. Collection never blocks a package response.
public final class ObservabilityStore: @unchecked Sendable {
    private enum Record: Sendable {
        case event(ObservedEvent)
        case service(ServiceReading)
        case downloadSeconds(Service, [DownloadSecondSampler.Peak])
        case network(LinkInterface, LinkSample)
    }

    private struct Pending {
        var records: [Record] = []
        var scheduled = false
        var dropped = 0
    }

    private let queue = DispatchQueue(label: "ch.appfruit.jcds-cache.observations")
    private let inventoryCache = Mutex<(root: String, version: String, timestamp: Date, inventory: MetricsSnapshot.Inventory)?>(nil)
    private let pending = Mutex(Pending())
    private let downloadSeconds = Mutex<[Service: DownloadSecondSampler]>([:])
    private let database: TelemetryDatabase
    private var lastDetailExpiryMinute: Int64?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let log = Logger(subsystem: "ch.appfruit.jcds-cache.events", category: "collector")
    static let networkThreshold = 70.0
    private static let clientTransferKind = "Paketübertragung"

    public init(directory: String) throws {
        var metadata = stat()
        guard lstat(directory, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFDIR,
              metadata.st_uid == geteuid(), (metadata.st_mode & 0o077) == 0 else {
            throw TelemetryDatabaseError.invalidDirectory
        }
        // SQLite's NOFOLLOW also rejects system aliases in the parent path, such as /var.
        guard let resolvedDirectory = realpath(directory, nil) else { throw TelemetryDatabaseError.invalidDirectory }
        defer { free(resolvedDirectory) }
        let path = String(cString: resolvedDirectory) + "/Observability.sqlite3"
        database = try TelemetryDatabase(path: path)
        guard chmod(path, 0o600) == 0 else { throw TelemetryDatabaseError.invalidDirectory }
        try database.script("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=FULL;

            CREATE TABLE IF NOT EXISTS events (
                id TEXT PRIMARY KEY, time REAL NOT NULL, kind TEXT NOT NULL, level TEXT NOT NULL,
                filename TEXT NOT NULL, subnet TEXT NOT NULL, search TEXT NOT NULL, ip TEXT,
                pressure INTEGER NOT NULL, payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS event_sequence (
                singleton INTEGER PRIMARY KEY CHECK(singleton = 1), latest INTEGER NOT NULL
            );
            INSERT OR IGNORE INTO event_sequence VALUES (1, 0);
            CREATE INDEX IF NOT EXISTS event_time ON events(time, id);
            CREATE INDEX IF NOT EXISTS event_kind ON events(kind, time);
            CREATE INDEX IF NOT EXISTS event_level ON events(level, time);
            CREATE INDEX IF NOT EXISTS service_event_time ON events(kind, time)
                WHERE kind IN ('JCDS-Download', 'Speicher');
            CREATE TABLE IF NOT EXISTS demand (
                minute INTEGER PRIMARY KEY, requests INTEGER NOT NULL, local_hits INTEGER NOT NULL,
                shared INTEGER NOT NULL, downloads INTEGER NOT NULL
            );
            CREATE TRIGGER IF NOT EXISTS count_demand AFTER INSERT ON events
            WHEN new.kind = 'Paketabruf' OR (new.kind = 'JCDS-Download' AND json_extract(CAST(new.payload AS TEXT), '$.startedDownload') = 1)
            BEGIN
                INSERT INTO demand VALUES (
                    CAST(new.time / 60 AS INTEGER) * 60,
                    new.kind = 'Paketabruf',
                    coalesce(new.kind = 'Paketabruf' AND new.level = 'Info' AND json_extract(CAST(new.payload AS TEXT), '$.origin') = 'Cache', 0),
                    coalesce(new.kind = 'Paketabruf' AND json_extract(CAST(new.payload AS TEXT), '$.origin') = 'Geteilt', 0),
                    new.kind = 'JCDS-Download'
                ) ON CONFLICT(minute) DO UPDATE SET
                    requests = requests + excluded.requests, local_hits = local_hits + excluded.local_hits,
                    shared = shared + excluded.shared, downloads = downloads + excluded.downloads;
            END;
            CREATE TABLE IF NOT EXISTS service (time REAL PRIMARY KEY, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS download_activity (
                minute INTEGER PRIMARY KEY, clients INTEGER NOT NULL, jcds INTEGER
            );
            CREATE TABLE IF NOT EXISTS download_activity_seconds (
                second INTEGER PRIMARY KEY, clients INTEGER, jcds INTEGER
            );
            CREATE TABLE IF NOT EXISTS demand_seconds (
                second INTEGER PRIMARY KEY, requests INTEGER NOT NULL, local_hits INTEGER NOT NULL,
                shared INTEGER NOT NULL, downloads INTEGER NOT NULL
            );
            CREATE TRIGGER IF NOT EXISTS count_demand_seconds AFTER INSERT ON events
            WHEN new.kind = 'Paketabruf' OR (new.kind = 'JCDS-Download' AND json_extract(CAST(new.payload AS TEXT), '$.startedDownload') = 1)
            BEGIN
                INSERT INTO demand_seconds VALUES (
                    CAST(new.time AS INTEGER),
                    new.kind = 'Paketabruf',
                    coalesce(new.kind = 'Paketabruf' AND new.level = 'Info' AND json_extract(CAST(new.payload AS TEXT), '$.origin') = 'Cache', 0),
                    coalesce(new.kind = 'Paketabruf' AND json_extract(CAST(new.payload AS TEXT), '$.origin') = 'Geteilt', 0),
                    new.kind = 'JCDS-Download'
                ) ON CONFLICT(second) DO UPDATE SET
                    requests = requests + excluded.requests, local_hits = local_hits + excluded.local_hits,
                    shared = shared + excluded.shared, downloads = downloads + excluded.downloads;
            END;
            CREATE TABLE IF NOT EXISTS network (
                interface TEXT NOT NULL, time REAL NOT NULL, label TEXT NOT NULL, capacity REAL, rx REAL NOT NULL, tx REAL NOT NULL,
                PRIMARY KEY (interface, time)
            );
            CREATE INDEX IF NOT EXISTS network_time ON network(time);
            """)
    }

    public func record(_ event: ObservedEvent) { enqueue(.event(event)) }
    func record(_ reading: ServiceReading) { enqueue(.service(reading)) }
    func record(_ link: LinkInterface, sample: LinkSample) { enqueue(.network(link, sample)) }

    func updateDownloadCount(_ count: Int, service: Service, at time: Date = .now) {
        downloadSeconds.withLock { $0[service, default: .init()].update(count, at: time) }
    }

    func flushDownloadActivity(service: Service, at time: Date = .now, includingCurrent: Bool = false) {
        let completed = downloadSeconds.withLock {
            $0[service, default: .init()].takeCompleted(at: time, includingCurrent: includingCurrent)
        }
        if !completed.isEmpty { enqueue(.downloadSeconds(service, completed)) }
    }

    private func enqueue(_ item: Record) {
        let needsDrain = pending.withLock { state in
            guard state.records.count < 16_384 else { state.dropped += 1; return false }
            state.records.append(item)
            guard !state.scheduled else { return false }
            state.scheduled = true
            return true
        }
        if needsDrain { queue.async { self.drain() } }
    }

    private func drain() {
        let batch = pending.withLock { state -> [Record] in
            let result = Array(state.records.prefix(256))
            state.records.removeFirst(result.count)
            return result
        }

        var emitted: [ObservedEvent] = []
        do {
            try database.script("BEGIN IMMEDIATE")
            let previousSequence = try latestEventSequence()
            var sequence = previousSequence
            for record in batch {
                switch record {
                case .event(let event):
                    let updatingIncident = event.incident != nil
                    if updatingIncident {
                        let row = try database.statement("SELECT 1 FROM events WHERE id = ?", [.text(event.id)])
                        if try !row.step() { emitted.append(event) }
                    } else { emitted.append(event) }
                    sequence += 1
                    try insert(event, sequence: sequence, replace: updatingIncident)
                case .service(let reading):
                    try database.execute("INSERT OR REPLACE INTO service VALUES (?, ?)",
                                         [.real(reading.time.timeIntervalSince1970), .blob(try encoder.encode(reading))])
                case .downloadSeconds(let service, let peaks):
                    try persistDownloadSeconds(peaks, service: service)
                case .network(let link, let sample):
                    try database.execute("INSERT OR REPLACE INTO network VALUES (?, ?, ?, ?, ?, ?)", [
                        .text(link.id), .real(sample.time.timeIntervalSince1970), .text(link.label),
                        link.megabitsPerSecond.map(TelemetryDatabase.Value.real) ?? .null, .real(sample.receive), .real(sample.send)
                    ])
                }
            }
            if sequence != previousSequence {
                try database.execute("UPDATE event_sequence SET latest = ? WHERE singleton = 1", [.integer(sequence)])
            }
            try database.script("COMMIT")
            for event in emitted { emit(event) }
        } catch {
            try? database.script("ROLLBACK")
            log.error("Could not persist \(batch.count, privacy: .public) observations")
        }

        let (again, dropped) = pending.withLock { state in
            state.scheduled = !state.records.isEmpty
            let dropped = state.dropped
            state.dropped = 0
            return (state.scheduled, dropped)
        }
        if dropped > 0 { log.error("Collector queue full, dropped \(dropped, privacy: .public) observations") }
        if again { queue.async { self.drain() } }
    }

    private func persistDownloadMinute(_ minute: Int64, clients: Int, jcds: Int?) throws {
        try database.execute("""
            INSERT INTO download_activity VALUES (?, ?, ?)
            ON CONFLICT(minute) DO UPDATE SET clients = max(clients, excluded.clients),
                jcds = coalesce(max(jcds, excluded.jcds), jcds, excluded.jcds)
            WHERE excluded.clients > clients OR (excluded.jcds IS NOT NULL AND (jcds IS NULL OR excluded.jcds > jcds))
            """, [.integer(minute), .integer(Int64(clients)), jcds.map { .integer(Int64($0)) } ?? .null])
    }

    private func persistDownloadSeconds(_ peaks: [DownloadSecondSampler.Peak], service: Service) throws {
        for peak in peaks {
            let clients = service == .gateway ? peak.count : nil
            let jcds = service == .helper ? peak.count : nil
            try database.execute("""
                INSERT INTO download_activity_seconds VALUES (?, ?, ?)
                ON CONFLICT(second) DO UPDATE SET clients = coalesce(max(clients, excluded.clients), clients, excluded.clients),
                    jcds = coalesce(max(jcds, excluded.jcds), jcds, excluded.jcds)
                """, [.integer(peak.second), clients.map { .integer(Int64($0)) } ?? .null,
                      jcds.map { .integer(Int64($0)) } ?? .null])
            try persistDownloadMinute(peak.second / 60 * 60, clients: clients ?? 0, jcds: jcds)
        }
        if let latest = peaks.last, latest.second / 60 != lastDetailExpiryMinute {
            try expireDetailedSamples(before: latest.second - Int64(ObservationResolution.detailedRetentionSeconds))
            lastDetailExpiryMinute = latest.second / 60
        }
    }

    private func expireDetailedSamples(before cutoff: Int64) throws {
        try database.execute("DELETE FROM demand_seconds WHERE second < ?", [.integer(cutoff)])
        try database.execute("DELETE FROM download_activity_seconds WHERE second < ?", [.integer(cutoff)])
    }

    private func latestEventSequence() throws -> Int64 {
        // The existing rowids also cover databases created before the live feed was introduced.
        let row = try database.statement("""
            SELECT max(latest, coalesce((SELECT max(rowid) FROM events), 0)) FROM event_sequence WHERE singleton = 1
            """)
        _ = try row.step()
        return row.int(0)
    }

    private func insert(_ event: ObservedEvent, sequence: Int64, replace: Bool) throws {
        let query = replace ? "INSERT OR REPLACE" : "INSERT OR IGNORE"
        let search = [event.id, event.filename ?? "", event.subnet ?? "", event.title, event.correlation ?? "",
                      event.status.map(String.init) ?? ""].joined(separator: " ")
        let ip = event.clientIP
        var redacted = event
        redacted.clientIP = nil
        // Store starts outside the completed-request rollups. Keep the payload compatible with older readers.
        let kind = event.kind == .request && event.startedDownload ? Self.clientTransferKind : event.kind.rawValue
        // Keep the IP in a separate column so non-debug queries never select it.
        try database.execute(query + " INTO events (rowid, id, time, kind, level, filename, subnet, search, ip, pressure, payload) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", [
            .integer(sequence), .text(event.id), .real(event.time.timeIntervalSince1970), .text(kind), .text(event.level.rawValue),
            .text(event.filename ?? ""), .text(event.subnet ?? ""), .text(search), ip.map(TelemetryDatabase.Value.text) ?? .null,
            .integer(Int64(event.pressure ?? 0)), .blob(try encoder.encode(redacted))
        ])
    }

    func expire(retentionDays: Int, now: Date = .now) {
        queue.async {
            let cutoff = now.timeIntervalSince1970 - Double(retentionDays * 86_400)
            do {
                // Bound work per transaction. Large backlogs drain at subsequent sweeps.
                for table in ["events", "service", "network", "demand", "download_activity"] {
                    let column = table == "demand" || table == "download_activity" ? "minute" : "time"
                    try self.database.execute("DELETE FROM \(table) WHERE rowid IN (SELECT rowid FROM \(table) WHERE \(column) < ? LIMIT 20_000)", [.real(cutoff)])
                }
                try self.expireDetailedSamples(
                    before: Int64(now.timeIntervalSince1970) - Int64(ObservationResolution.detailedRetentionSeconds))
            } catch {
                self.log.error("Could not expire telemetry")
            }
        }
    }

    private func emit(_ event: ObservedEvent) {
        let category: String
        switch event.kind {
        case .request: category = "request"
        case .download: category = "upstream"
        case .network: category = "network"
        case .storage: category = "storage"
        case .service: category = event.downloadAuthenticationEvent == true ? "authentication" : "service"
        }
        let logger = Logger(subsystem: "ch.appfruit.jcds-cache.events", category: category)
        let origin = (event.servedFrom ?? event.origin)?.rawValue ?? "-"
        let package = event.filename.map { String(reflecting: $0) } ?? "-"
        let clientIP = event.clientIP ?? "-"
        let method = event.method ?? "-"
        let status = event.status ?? 0
        let level: OSLogType = event.level == .error ? .error : .default
        logger.log(level: level, "event_id=\(event.id, privacy: .public) status=\(status, privacy: .public) method=\(method, privacy: .public) client_ip=\(clientIP, privacy: .public) package=\(package, privacy: .public) source=\(origin, privacy: .public) milliseconds=\(event.milliseconds ?? 0, privacy: .public) bytes=\(event.bytes ?? 0, privacy: .public) count=\(event.occurrences ?? 1, privacy: .public) message=\(event.title, privacy: .public)")
    }

    public func query(_ query: ObservationQuery, policy: ObservabilityPolicy, cacheRoot: String?,
                      now: Date = .now) throws -> ObservationReply {
        if let chartOffset = query.liveChartOffsetSeconds {
            let maxOffset = ObservationResolution.detailedRetentionSeconds - ObservationResolution.liveChartSeconds
            let offset = min(max(chartOffset, 0), maxOffset)
            return try queue.sync {
                ObservationReply(debugEnabled: false, liveCharts: try liveCharts(endingAt: now.addingTimeInterval(-Double(offset))))
            }
        }
        let end = now.timeIntervalSince1970
        let hours = min(policy.retentionDays * 24, max(1, query.hours ?? policy.retentionDays * 24))
        let start = end - Double(hours * 3_600)
        if query.eventsOnly {
            return try queue.sync { try eventPage(query, start: start, debug: policy.debug) }
        }
        // The cache directory scan runs outside the SQLite writer queue.
        let inventory = cacheRoot.flatMap { cachedInventory(root: $0, at: now) }
        return try queue.sync {
            if let details = query.serviceDetails {
                let result = try serviceDiagnostics(start: start, end: end, hours: hours, inventory: inventory,
                                                    includeHistory: details == .upstreamHistory)
                return ObservationReply(debugEnabled: false, serviceDiagnostics: result)
            }
            let snapshot = try dashboard(start: start, end: end, hours: hours, inventory: inventory)
            return ObservationReply(snapshot: snapshot, debugEnabled: policy.debug)
        }
    }

    // Outcome events have a byte count, including zero. Start events and
    // failures before contacting JCDS leave the count absent.
    private static let completedUpstreamTransfers = """
        kind = 'JCDS-Download'
        AND coalesce(json_extract(CAST(payload AS TEXT), '$.startedDownload'), 0) = 0
        AND json_type(CAST(payload AS TEXT), '$.bytes') = 'integer'
        """

    private func serviceDiagnostics(start: Double, end: Double, hours: Int, inventory: MetricsSnapshot.Inventory?,
                                    includeHistory: Bool) throws -> ServiceDiagnostics {
        try database.script("BEGIN DEFERRED")
        defer { try? database.script("ROLLBACK") }
        let storage = try database.statement("""
            SELECT time FROM events
            WHERE kind = 'Speicher' AND time BETWEEN ? AND ? AND pressure = 100
            ORDER BY time DESC LIMIT 1
            """, [.real(end - 900), .real(end)])
        let rejection = try storage.step() ? Date(timeIntervalSince1970: storage.double(0)) : nil
        let row = try database.statement("""
            SELECT payload FROM events WHERE \(Self.completedUpstreamTransfers) AND time <= ?
            ORDER BY time DESC, rowid DESC LIMIT 1
            """, [.real(end)])
        var lastTransfer: ServiceDiagnostics.Transfer?
        if try row.step() {
            let event = try decoder.decode(ObservedEvent.self, from: row.data(0))
            lastTransfer = .init(time: event.time, verified: event.level == .success, httpStatus: event.upstreamStatus,
                                 failure: event.upstreamFailure)
        }
        let history = includeHistory ? try upstreamHistory(start: start, end: end, hours: hours) : nil
        return ServiceDiagnostics(cachedPackages: inventory?.packageCount, cachedBytes: inventory?.packageBytes,
                                  recentStorageRejection: rejection, lastTransfer: lastTransfer, upstreamHistory: history)
    }

    private func upstreamHistory(start: Double, end: Double, hours: Int) throws -> ServiceDiagnostics.History {
        let minutes = ObservationResolution.intervalMinutes(hours: hours)
        let seconds = Int64(minutes * 60)
        let rows = try database.statement("""
            SELECT (CAST(time AS INTEGER) / ?) * ?, sum(level = 'Info'), sum(level != 'Info'),
                   sum(json_extract(CAST(payload AS TEXT), '$.bytes'))
            FROM events WHERE \(Self.completedUpstreamTransfers) AND time BETWEEN ? AND ?
            GROUP BY 1 ORDER BY 1
            """, [.integer(seconds), .integer(seconds), .real(start), .real(end)])
        var intervals: [ServiceDiagnostics.Interval] = []
        while try rows.step() {
            intervals.append(.init(start: Date(timeIntervalSince1970: Double(rows.int(0))),
                                   verified: Int(rows.int(1)), failed: Int(rows.int(2)), bytes: rows.int(3)))
        }
        return .init(interval: DateInterval(start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end)),
                     intervalMinutes: minutes, samples: intervals)
    }

    private func liveCharts(endingAt endTime: Date) throws -> LiveChartSnapshot {
        // Read both series from the same committed state while the helper writes.
        try database.script("BEGIN DEFERRED")
        defer { try? database.script("ROLLBACK") }
        let end = Int64(floor(endTime.timeIntervalSince1970))
        let start = end - Int64(ObservationResolution.liveChartSeconds)
        let bounds: [TelemetryDatabase.Value] = [.integer(start), .integer(end)]
        let activity = try database.statement("""
            SELECT second, clients, jcds FROM download_activity_seconds
            WHERE second >= ? AND second < ? ORDER BY second
            """, bounds)
        var samples: [DownloadActivityInterval] = []
        while try activity.step() {
            samples.append(.init(start: Date(timeIntervalSince1970: Double(activity.int(0))),
                                 clients: activity.optionalInt(1).map(Int.init), jcds: activity.optionalInt(2).map(Int.init)))
        }
        let requests = try database.statement("""
            SELECT second, requests, local_hits, shared, downloads FROM demand_seconds
            WHERE second >= ? AND second < ? ORDER BY second
            """, bounds)
        var demand: [DemandInterval] = []
        var hasRequest = try requests.step()
        let firstSample = samples.first.map { Int64($0.start.timeIntervalSince1970) } ?? end
        let firstRequest = hasRequest ? requests.int(0) : end
        for second in min(firstSample, firstRequest)..<end {
            let time = Date(timeIntervalSince1970: Double(second))
            if hasRequest, requests.int(0) == second {
                demand.append(.init(time: time, requests: Int(requests.int(1)), cacheHits: Int(requests.int(2)),
                                    sharedRequests: Int(requests.int(3)), downloads: Int(requests.int(4))))
                hasRequest = try requests.step()
            } else {
                demand.append(.init(time: time, requests: 0, cacheHits: 0, sharedRequests: 0, downloads: 0))
            }
        }
        let interval = DateInterval(start: Date(timeIntervalSince1970: Double(start)), end: Date(timeIntervalSince1970: Double(end)))
        return LiveChartSnapshot(interval: interval, demand: demand,
                                 downloadActivity: .init(intervalMinutes: 1, points: samples, resolutionSeconds: 1))
    }

    private func cachedInventory(root: String, at now: Date) -> MetricsSnapshot.Inventory? {
        let version = try? CacheStore.inventoryVersion(root: root)
        if let version, let existing = inventoryCache.withLock({ $0 }), existing.root == root, existing.version == version,
           now.timeIntervalSince(existing.timestamp) < 20 {
            return existing.inventory
        }
        guard let fresh = try? CacheStore(root: root).metricsInventory(policy: .init(mode: .full, itemLimit: Int.max)) else { return nil }
        if let version { inventoryCache.withLock { $0 = (root, version, now, fresh) } }
        return fresh
    }

    private func eventPage(_ query: ObservationQuery, start: Double, debug: Bool) throws -> ObservationReply {
        let field = debug ? "ip" : "NULL"
        let latest = try latestEventSequence()
        let after = query.afterEventSequence.map { max(0, $0) }
        var sql = "SELECT payload, \(field), rowid FROM events WHERE time >= ? AND rowid <= ?"
        var arguments: [TelemetryDatabase.Value] = [.real(start), .integer(latest)]
        if let after {
            sql += " AND rowid > ?"
            arguments.append(.integer(after))
        }
        if let level = query.level { sql += " AND level = ?"; arguments.append(.text(level.rawValue)) }
        if query.kind == .request {
            sql += " AND kind IN (?, ?)"
            arguments += [.text(EventKind.request.rawValue), .text(Self.clientTransferKind)]
        } else if let kind = query.kind {
            sql += " AND kind = ?"
            arguments.append(.text(kind.rawValue))
        }
        if let cursor = query.cursor {
            sql += " AND (time, id) < (?, ?)"
            arguments += [.real(cursor.time.timeIntervalSince1970), .text(cursor.id)]
        }
        let search = String(query.search.prefix(128)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty {
            if debug {
                sql += " AND (instr(lower(search), lower(?)) > 0 OR instr(lower(ip), lower(?)) > 0)"
                arguments += [.text(search), .text(search)]
            } else {
                sql += " AND instr(lower(search), lower(?)) > 0"
                arguments.append(.text(search))
            }
        }
        let order = after == nil ? "time DESC, id DESC" : "rowid ASC"
        let rows = try database.statement(sql + " ORDER BY " + order + " LIMIT 251", arguments)
        var events: [ObservedEvent] = []
        var sequence = after ?? latest
        while try rows.step() {
            if events.count == 250 {
                return ObservationReply(events: events, hasMore: true, debugEnabled: debug, eventSequence: sequence,
                                        eventWindowStart: Date(timeIntervalSince1970: start))
            }
            var event = try decoder.decode(ObservedEvent.self, from: rows.data(0))
            let ip = rows.text(1)
            event.clientIP = debug && !ip.isEmpty ? ip : nil
            events.append(event)
            if after != nil { sequence = rows.int(2) }
        }
        return ObservationReply(events: events, debugEnabled: debug, eventSequence: latest,
                                eventWindowStart: Date(timeIntervalSince1970: start))
    }

    private func dashboard(start: Double, end: Double, hours: Int,
                           inventory: MetricsSnapshot.Inventory?) throws -> ObservationSnapshot {
        let networkInterval = ObservationResolution.networkIntervalSeconds(hours: hours)
        let demandMinutes = ObservationResolution.intervalMinutes(hours: hours)
        let demand = try demandIntervals(start: start, end: end, minutes: demandMinutes)
        let subnets = try groupedRequests(column: "subnet", start: start, end: end).map { SubnetDemand(prefix: $0.0, requests: $0.1) }
        let packageRequests = try groupedRequests(column: "filename", start: start, end: end)
        let index = Dictionary(uniqueKeysWithValues: (inventory?.packages ?? []).map { ($0.filename, $0.sizeBytes) })
        let requested = Dictionary(uniqueKeysWithValues: packageRequests)
        let names = Set(index.keys).union(requested.keys)
        let packages = names.map { PackageDemand(name: $0, bytes: index[$0], cached: index[$0] != nil, requests: requested[$0, default: 0]) }
            .sorted { ($0.requests, $0.name) > ($1.requests, $1.name) }
        let pressure = try database.statement("SELECT coalesce(max(pressure), 0) FROM events WHERE time BETWEEN ? AND ? AND kind = ?",
                                              [.real(start), .real(end), .text(EventKind.storage.rawValue)])
        _ = try pressure.step()
        let network = try networkDashboard(start: start, end: end, interval: networkInterval)
        let incidents = try database.statement("SELECT payload FROM events WHERE kind = ? AND time BETWEEN ? AND ? ORDER BY time DESC LIMIT 500",
                                               [.text(EventKind.network.rawValue), .real(start), .real(end)])
        var episodes: [LinkIncident] = []
        while try incidents.step() {
            if let episode = try decoder.decode(ObservedEvent.self, from: incidents.data(0)).incident { episodes.append(episode) }
        }
        let sampleSpan = hours <= 1 ? 15 : hours <= 6 ? 60 : networkInterval * 2
        let service = try database.statement("""
            SELECT s.payload FROM service AS s JOIN
            (SELECT max(time) AS time FROM service WHERE time BETWEEN ? AND ? GROUP BY CAST((time - ?) / ? AS INTEGER)) AS latest
            ON s.time = latest.time ORDER BY s.time
            """, [.real(start), .real(end), .real(start), .integer(Int64(sampleSpan))])
        var readings: [ServiceReading] = []
        while try service.step() { readings.append(try decoder.decode(ServiceReading.self, from: service.data(0))) }
        return ObservationSnapshot(interval: DateInterval(start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end)),
                                   demand: demand, intervalMinutes: demandMinutes, subnets: subnets, packages: packages,
                                   pressure: .init(percent: Int(pressure.int(0))), cachedPackages: inventory?.packageCount ?? 0,
                                   links: network.links, linkSamples: network.samples, incidents: episodes, serviceReadings: readings,
                                   servedData: try servedData(start: start, end: end), cachedPackageBytes: inventory?.packageBytes,
                                   downloadActivity: try downloadActivity(start: start, end: end, hours: hours))
    }

    private func demandIntervals(start: Double, end: Double, minutes demandMinutes: Int) throws -> [DemandInterval] {
        let demandSpan = Double(demandMinutes * 60)
        let bucketStart = floor(start / demandSpan) * demandSpan
        let firstMinute = floor(start / 60) * 60
        let summary = try database.statement("""
            SELECT CAST((minute - ?) / ? AS INTEGER), sum(requests), sum(local_hits), sum(shared), sum(downloads)
            FROM demand WHERE minute BETWEEN ? AND ? GROUP BY 1
            """, [.real(bucketStart), .integer(Int64(demandSpan)), .real(firstMinute), .real(end)])
        var counts: [Int: DemandInterval] = [:]
        while try summary.step() {
            let index = Int(summary.int(0))
            counts[index] = DemandInterval(time: Date(timeIntervalSince1970: bucketStart + Double(index) * demandSpan),
                                           requests: Int(summary.int(1)), cacheHits: Int(summary.int(2)),
                                           sharedRequests: Int(summary.int(3)), downloads: Int(summary.int(4)))
        }
        return stride(from: bucketStart, through: end, by: demandSpan).enumerated().map { index, time in
            counts[index] ?? DemandInterval(time: Date(timeIntervalSince1970: time), requests: 0, cacheHits: 0, sharedRequests: 0, downloads: 0)
        }
    }

    public func widgetSnapshot(hours: Int, cacheRoot: String?, current: CacheOperationalStatus?,
                               now: Date = .now) throws -> WidgetSnapshot {
        let hours = hours == 1 ? 1 : 24
        let end = now.timeIntervalSince1970
        let start = end - Double(hours * 3_600)
        let demandMinutes = ObservationResolution.intervalMinutes(hours: hours)
        let inventory = cacheRoot.flatMap { cachedInventory(root: $0, at: now) }
        return try queue.sync {
            let demand = try demandIntervals(start: start, end: end, minutes: demandMinutes)
            // Bound the display to the three busiest groups plus a single remainder.
            let ranked = try groupedRequests(column: "subnet", start: start, end: end)
            var subnets = ranked.prefix(3).map { SubnetDemand(prefix: $0.0, requests: $0.1) }
            if ranked.count > 3 {
                subnets.append(.init(prefix: "Weitere Netze", requests: ranked.dropFirst(3).reduce(0) { $0 + $1.1 }))
            }
            let networkInterval = ObservationResolution.networkIntervalSeconds(hours: hours)
            let network = try networkDashboard(start: start, end: end, interval: networkInterval)
            let link = network.links.first { $0.id == "en0" } ?? network.links.first
            let pressure = try database.statement(
                "SELECT max(pressure) FROM events WHERE time BETWEEN ? AND ? AND kind = ?",
                [.real(start), .real(end), .text(EventKind.storage.rawValue)]
            )
            _ = try pressure.step()
            let hasRequests = demand.contains { $0.requests > 0 }
            let hasCache = cacheRoot != nil
            let history = try downloadActivity(start: start, end: end, hours: hours)
            return WidgetSnapshot(
                interval: DateInterval(start: Date(timeIntervalSince1970: start), end: now),
                demandIntervalMinutes: demandMinutes,
                demand: hasRequests || hasCache ? demand : [],
                downloadActivity: history, subnets: subnets,
                link: link, linkSamples: link.flatMap { network.samples[$0.id] } ?? [],
                dataServed: hasCache || hasRequests ? try servedData(start: start, end: end).total : nil,
                cachedPackages: inventory?.packageCount, cachedBytes: inventory?.packageBytes,
                pressure: pressure.optionalInt(0).map(Int.init) ?? (hasCache ? 0 : nil),
                activeClients: current?.traffic?.activeDownloads, activeJCDS: current?.helper?.activeDownloads
            )
        }
    }

    private func downloadActivity(start: Double, end: Double, hours: Int) throws -> DownloadActivityHistory {
        let minutes = ObservationResolution.intervalMinutes(hours: hours)
        let span = Int64(minutes * 60)
        let rows = try database.statement("""
            SELECT (minute / ?) * ?, max(clients), max(jcds) FROM download_activity
            WHERE minute BETWEEN ? AND ? GROUP BY 1 ORDER BY 1
            """, [.integer(span), .integer(span), .real(floor(start / 60) * 60), .real(end)])
        var points: [DownloadActivityInterval] = []
        while try rows.step() {
            points.append(.init(start: Date(timeIntervalSince1970: Double(rows.int(0))), clients: Int(rows.int(1)),
                                jcds: rows.optionalInt(2).map(Int.init)))
        }
        return .init(intervalMinutes: minutes, points: points)
    }

    private func servedData(start: Double, end: Double) throws -> ServedData {
        // Before servedFrom was recorded, a 206 always read from the published cache.
        let row = try database.statement("""
            WITH responses AS (
                SELECT coalesce(json_extract(CAST(payload AS TEXT), '$.bytes'), 0) AS bytes,
                    coalesce(json_extract(CAST(payload AS TEXT), '$.servedFrom'),
                             CASE WHEN json_extract(CAST(payload AS TEXT), '$.status') = 206 THEN ?
                                  ELSE json_extract(CAST(payload AS TEXT), '$.origin') END) AS source
                FROM events
                WHERE kind = ? AND time BETWEEN ? AND ?
                    AND json_extract(CAST(payload AS TEXT), '$.method') = 'GET'
                    AND json_extract(CAST(payload AS TEXT), '$.status') IN (200, 206)
            )
            SELECT coalesce(sum(bytes), 0),
                   coalesce(sum(bytes) FILTER (WHERE source = ?), 0),
                   coalesce(sum(bytes) FILTER (WHERE source = ?), 0),
                   coalesce(sum(bytes) FILTER (WHERE source = ?), 0)
            FROM responses
            """, [.text(PackageOrigin.local.rawValue), .text(EventKind.request.rawValue), .real(start), .real(end),
                    .text(PackageOrigin.local.rawValue), .text(PackageOrigin.shared.rawValue), .text(PackageOrigin.jcds.rawValue)])
        _ = try row.step()
        let downloads = try database.statement("""
            SELECT coalesce(sum(json_extract(CAST(payload AS TEXT), '$.bytes')), 0)
            FROM events WHERE kind = ? AND time BETWEEN ? AND ?
                AND coalesce(json_extract(CAST(payload AS TEXT), '$.startedDownload'), 0) = 0
            """, [.text(EventKind.download.rawValue), .real(start), .real(end)])
        _ = try downloads.step()
        return ServedData(total: row.int(0), cache: row.int(1), shared: row.int(2), jcds: row.int(3), downloadedFromJCDS: downloads.int(0))
    }

    private func groupedRequests(column: String, start: Double, end: Double) throws -> [(String, Int)] {
        let rows = try database.statement("""
            SELECT \(column), count(*) FROM events
            WHERE time BETWEEN ? AND ? AND kind = ? AND \(column) <> '' GROUP BY \(column) ORDER BY 2 DESC, 1
            """, [.real(start), .real(end), .text(EventKind.request.rawValue)])
        var result: [(String, Int)] = []
        while try rows.step() { result.append((rows.text(0), Int(rows.int(1)))) }
        return result
    }

    private func networkDashboard(start: Double, end: Double, interval: Int) throws -> (links: [LinkInterface], samples: [String: [LinkSample]]) {
        let links = try database.statement("""
            SELECT n.interface, n.label, n.capacity FROM network n JOIN
            (SELECT interface, max(time) AS time FROM network WHERE time BETWEEN ? AND ? GROUP BY interface) l
            ON n.interface = l.interface AND n.time = l.time ORDER BY n.interface
            """, [.real(start), .real(end)])
        var interfaces: [LinkInterface] = []
        while try links.step() {
            interfaces.append(LinkInterface(id: links.text(0), label: links.text(1), megabitsPerSecond: links.optionalDouble(2)))
        }
        let rows = try database.statement("""
            SELECT interface, max(time), max(rx), max(tx), max(max(rx, tx) / nullif(capacity, 0))
            FROM network WHERE time BETWEEN ? AND ?
            GROUP BY interface, CAST((time - ?) / ? AS INTEGER) ORDER BY interface, max(time)
            """, [.real(start), .real(end), .real(start), .integer(Int64(interval))])
        var samples: [String: [LinkSample]] = [:]
        while try rows.step() {
            samples[rows.text(0), default: []].append(LinkSample(time: Date(timeIntervalSince1970: rows.double(1)),
                                                                receive: rows.double(2), send: rows.double(3),
                                                                utilization: rows.optionalDouble(4)))
        }
        return (interfaces, samples)
    }
}
