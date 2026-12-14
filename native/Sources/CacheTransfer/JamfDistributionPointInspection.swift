import Foundation
import PlatformIPC

public struct JamfDistributionPointSettings: Sendable {
    public let revision: CachePreferences.Revision
    let target: JamfDistributionPointTarget
}

struct JamfDistributionPointTarget: Sendable {
    let hostname: String?
    let dnsSANs: [String]
    let desiredNames: [String]
    let cachePort: Int

    var hasNames: Bool { !dnsSANs.isEmpty || !desiredNames.isEmpty || hostname != nil }

    func match(_ server: String) -> JamfDistributionPoint.Match? {
        let name = Self.normalized(server)
        guard !name.isEmpty else { return nil }
        if let hostname, Self.normalized(hostname) == name { return .hostname }
        if dnsSANs.contains(where: { Self.normalized($0) == name }) { return .dnsSAN }
        if desiredNames.contains(where: { Self.normalized($0) == name }) { return .pendingName }
        return nil
    }

    static func normalized(_ value: String) -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name.hasSuffix(".") ? String(name.dropLast()) : name
    }
}

struct JamfDistributionPointInspection: Sendable {
    typealias Problem = JamfDistributionPointReport.Problem
    typealias Read = @Sendable ([String], [URLQueryItem], Problem, Int) async throws -> Data

    private let read: Read
    private static let pointPath = ["api", "v1", "distribution-points"]
    private static let segmentPath = ["JSSResource", "networksegments"]
    private static let classicPointPath = ["JSSResource", "distributionpoints"]
    private static let maxEntries = 10_000

    init(read: @escaping Read) { self.read = read }

    func inspect(_ target: JamfDistributionPointTarget) async throws -> JamfDistributionPointReport {
        let points = try await allPoints()
        let matched = points.compactMap { point in target.match(point.serverName).map { (point, $0) } }
        guard !matched.isEmpty else {
            return JamfDistributionPointReport(checkedAt: .now, cachePort: target.cachePort, points: [])
        }
        async let assignments = segmentAssignments()
        let namesByID = Dictionary(uniqueKeysWithValues: points.map { ($0.id, $0.name) })
        let idsByName = Dictionary(grouping: points, by: \.name)
        let failovers = await failoverTargets(matched.map { $0.0 }, namesByID: namesByID)
        let (segments, segmentProblem) = await assignments
        let byDistributionPoint = segments.map { Dictionary(grouping: $0, by: \.distributionPoint) }
        let results = matched.map { point, match in
            let assigned = byDistributionPoint.flatMap { grouped -> [JamfNetworkSegment]? in
                let referring = grouped[point.name] ?? []
                // Classic API identifies the assignment by name. An ambiguous name cannot prove an assignment.
                guard referring.isEmpty || idsByName[point.name]?.count == 1 else { return nil }
                return referring.map(\.segment).sorted {
                    $0.name == $1.name ? $0.id < $1.id : $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
            }
            return JamfDistributionPoint(
                id: point.id, name: point.name, host: JamfDistributionPointTarget.normalized(point.serverName),
                match: match, httpsEnabled: point.httpsEnabled ?? false, httpsPort: point.httpsPort,
                httpsContext: point.httpsContext, httpsAuthentication: point.httpsSecurityType,
                failover: failovers[point.id] ?? .unknown, segments: assigned
            )
        }
        return JamfDistributionPointReport(checkedAt: .now, cachePort: target.cachePort, points: results,
                                           segmentProblem: segmentProblem)
    }

    private func allPoints() async throws -> [Point] {
        let pageSize = 100
        var entries: [Point] = []
        var ids: Set<String> = []
        for page in 0..<(Self.maxEntries / pageSize) {
            let query = [URLQueryItem(name: "page", value: String(page)),
                         URLQueryItem(name: "page-size", value: String(pageSize)),
                         URLQueryItem(name: "sort", value: "id:asc")]
            let data = try await read(Self.pointPath, query, .distributionPointPrivilege, 2 * 1024 * 1024)
            let response = try Self.decoded(PointPage.self, data)
            guard (0...Self.maxEntries).contains(response.totalCount),
                  entries.count + response.results.count <= response.totalCount,
                  response.results.count <= pageSize else { throw Problem.invalidResponse }
            for point in response.results {
                guard !point.id.isEmpty, ids.insert(point.id).inserted,
                      !point.name.isEmpty, point.name.utf8.count <= 1_024,
                      point.httpsPort.map({ (1...65_535).contains($0) }) != false else { throw Problem.invalidResponse }
                entries.append(point)
            }
            if entries.count == response.totalCount { return entries }
            guard response.results.count == pageSize else { throw Problem.invalidResponse }
        }
        throw Problem.invalidResponse
    }

    private func segmentAssignments() async -> ([SegmentDetail]?, Problem?) {
        do {
            let data = try await read(Self.segmentPath, [], .networkSegmentPrivilege, 4 * 1024 * 1024)
            let items = try Self.decoded(SegmentList.self, data).items
            let ids = items.map(\.id)
            guard ids.count <= Self.maxEntries, ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count
            else { throw Problem.invalidResponse }
            var segments: [SegmentDetail] = []
            // Chunk the detail reads to avoid exhausting Jamf's request budget on large tenants.
            for start in stride(from: 0, to: ids.count, by: 8) {
                try Task.checkCancellation()
                let batch = ids[start..<min(start + 8, ids.count)]
                let details = try await withThrowingTaskGroup(of: SegmentDetail.self) { group in
                    for id in batch {
                        group.addTask {
                            let data = try await read(Self.segmentPath + ["id", String(id)], [], .networkSegmentPrivilege, 128 * 1024)
                            let detail = try Self.decoded(SegmentDetailEnvelope.self, data).detail
                            guard detail.id == id else { throw Problem.invalidResponse }
                            return detail
                        }
                    }
                    var result: [SegmentDetail] = []
                    for try await detail in group { result.append(detail) }
                    return result
                }
                segments.append(contentsOf: details)
            }
            return (segments, nil)
        } catch {
            return (nil, Self.problem(for: error))
        }
    }

    private func failoverTargets(_ points: [Point], namesByID: [String: String]) async -> [String: JamfDistributionPoint.Failover] {
        var result: [String: JamfDistributionPoint.Failover] = [:]
        for point in points {
            if Task.isCancelled { break }
            if let id = point.backupDistributionPointId, let name = namesByID[id] {
                result[point.id] = .distributionPoint(name)
            } else if let classicID = Int(point.id), classicID > 0,
                      let data = try? await read(Self.classicPointPath + ["id", String(classicID)], [],
                                                 .distributionPointPrivilege, 128 * 1024),
                      let response = try? Self.decoded(ClassicPointEnvelope.self, data) {
                result[point.id] = response.distribution_point.failover
            }
        }
        return result
    }

    static func problem(for error: Error) -> Problem {
        if let problem = error as? Problem { return problem }
        switch error as? JamfAPIError {
        case .invalidConfiguration: return .configuration
        case .credentials: return .credentials
        case .invalidResponse: return .invalidResponse
        case .timeout: return .timeout
        default: return .unavailable
        }
    }

    private static func decoded<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw Problem.invalidResponse }
    }

    private struct PointPage: Decodable {
        let totalCount: Int
        let results: [Point]
    }

    private struct Point: Decodable {
        let id: String
        let name: String
        let serverName: String
        let httpsEnabled: Bool?
        let httpsPort: Int?
        let httpsContext: String?
        let httpsSecurityType: String?
        let backupDistributionPointId: String?
    }

    private struct SegmentList: Decodable {
        struct Item: Decodable { let id: Int }
        private struct Envelope: Decodable {
            let network_segments: [Item]
            let size: Int?
        }
        let items: [Item]

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let envelope = try? value.decode(Envelope.self) {
                guard envelope.size == nil || envelope.size == envelope.network_segments.count else {
                    throw Problem.invalidResponse
                }
                items = envelope.network_segments
            } else {
                items = try value.decode([Item].self)
            }
        }
    }

    private struct SegmentDetailEnvelope: Decodable {
        private struct Envelope: Decodable { let network_segment: SegmentDetail }
        let detail: SegmentDetail

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let envelope = try? value.decode(Envelope.self) {
                detail = envelope.network_segment
            } else {
                detail = try value.decode(SegmentDetail.self)
            }
        }
    }

    private struct SegmentDetail: Decodable, Sendable {
        let id: Int
        let name: String
        let starting_address: String
        let ending_address: String
        let distribution_point: String?

        var distributionPoint: String { distribution_point ?? "" }
        var segment: JamfNetworkSegment {
            JamfNetworkSegment(id: id, name: name, firstAddress: starting_address, lastAddress: ending_address)
        }
    }

    private struct ClassicPointEnvelope: Decodable {
        struct ClassicPoint: Decodable {
            let failover_point: String?

            var failover: JamfDistributionPoint.Failover {
                guard let name = failover_point?.trimmingCharacters(in: .whitespacesAndNewlines) else { return .unknown }
                switch name.lowercased() {
                case "cloud distribution point", "jamf cloud distribution service", "jcds": return .cloud
                case "", "none", "no failover": return .none
                default: return .distributionPoint(name)
                }
            }
        }
        let distribution_point: ClassicPoint
    }
}
