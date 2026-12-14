import Foundation
import PlatformIPC
import Testing
@testable import CacheTransfer

struct JamfDistributionPointTests {
    private let target = JamfDistributionPointTarget(
        hostname: "cache.example.org", dnsSANs: ["packages.example.org"], desiredNames: ["next.example.org"], cachePort: 8443
    )

    @Test func preservesEveryMatchAndAssignsItsOwnSegments() async throws {
        let inspector = JamfDistributionPointInspection { path, query, privilege, _ in
            switch path {
            case ["api", "v1", "distribution-points"]:
                #expect(query.contains(URLQueryItem(name: "page", value: "0")))
                #expect(privilege == .distributionPointPrivilege)
                return Self.data("""
                {"totalCount":5,"results":[
                  {"id":"1","name":"Office","serverName":"CACHE.example.org.","httpsEnabled":true,"httpsPort":443},
                  {"id":"2","name":"Wireless","serverName":"packages.example.org","httpsEnabled":true,"httpsPort":8443,"backupDistributionPointId":"4"},
                  {"id":"3","name":"Pilot","serverName":"cache.example.org","httpsEnabled":false,"httpsPort":443},
                  {"id":"4","name":"Other","serverName":"other.example.org","httpsEnabled":true},
                  {"id":"5","name":"New name","serverName":"next.example.org","httpsEnabled":true,"httpsPort":8443}
                ]}
                """)
            case ["JSSResource", "networksegments"]:
                #expect(privilege == .networkSegmentPrivilege)
                return Self.data(#"{"network_segments":[{"id":41},{"id":42},{"id":43}]}"#)
            case ["JSSResource", "networksegments", "id", "41"]:
                return Self.segment(id: 41, point: "Office")
            case ["JSSResource", "networksegments", "id", "42"]:
                return Self.segment(id: 42, point: "Wireless")
            case ["JSSResource", "networksegments", "id", "43"]:
                return Self.segment(id: 43, point: "Other")
            case ["JSSResource", "distributionpoints", "id", "1"]:
                return Self.data(#"{"distribution_point":{"failover_point":"Cloud Distribution Point"}}"#)
            case ["JSSResource", "distributionpoints", "id", "3"]:
                return Self.data(#"{"distribution_point":{"failover_point":""}}"#)
            default:
                throw JamfDistributionPointReport.Problem.unsupported
            }
        }
        let report = try await inspector.inspect(target)
        #expect(report.cachePort == 8443)
        #expect(report.points.map(\.id) == ["1", "2", "3", "5"])
        #expect(report.points.map(\.match) == [.hostname, .dnsSAN, .hostname, .pendingName])
        #expect(report.points.map { $0.segments?.map(\.id) } == [[41], [42], [], []])
        #expect(report.points.map { $0.hasPortMismatch(cachePort: 8443) } == [true, false, false, false])
        #expect(report.points.map(\.failover) == [.cloud, .distributionPoint("Other"), .none, .unknown])
        #expect(report.segmentProblem == nil)
    }

    @Test func missingNetworkPrivilegeDoesNotEraseDistributionPointMatches() async throws {
        let inspector = JamfDistributionPointInspection { path, _, _, _ in
            switch path {
            case ["api", "v1", "distribution-points"]:
                return Self.data(#"{"totalCount":1,"results":[{"id":"1","name":"Office","serverName":"cache.example.org","httpsEnabled":true}]}"#)
            case ["JSSResource", "networksegments"]:
                throw JamfDistributionPointReport.Problem.networkSegmentPrivilege
            default:
                throw JamfDistributionPointReport.Problem.unsupported
            }
        }
        let report = try await inspector.inspect(target)
        let point = try #require(report.points.first)
        #expect(point.name == "Office")
        #expect(point.segments == nil)
        #expect(report.segmentProblem == .networkSegmentPrivilege)
        #expect(!point.hasPortMismatch(cachePort: 8443))
    }

    @Test func ambiguousClassicNamesDoNotAssignASegmentToTwoRecords() async throws {
        let inspector = JamfDistributionPointInspection { path, _, _, _ in
            switch path {
            case ["api", "v1", "distribution-points"]:
                return Self.data("""
                {"totalCount":2,"results":[
                  {"id":"1","name":"Same name","serverName":"cache.example.org"},
                  {"id":"2","name":"Same name","serverName":"other.example.org"}
                ]}
                """)
            case ["JSSResource", "networksegments"]:
                return Self.data(#"{"network_segments":[{"id":41}]}"#)
            case ["JSSResource", "networksegments", "id", "41"]:
                return Self.segment(id: 41, point: "Same name")
            default:
                throw JamfDistributionPointReport.Problem.unsupported
            }
        }
        let report = try await inspector.inspect(target)
        let point = try #require(report.points.first)
        #expect(report.points.count == 1)
        #expect(point.segments == nil)
        #expect(report.segmentProblem == nil)
    }

    @Test func readsAllPagesAndSkipsSegmentsWhenNoMatchingNameExists() async throws {
        let inspector = JamfDistributionPointInspection { path, query, _, _ in
            guard path == ["api", "v1", "distribution-points"] else {
                Issue.record("An unrelated Jamf record should not trigger further reads.")
                throw JamfDistributionPointReport.Problem.invalidResponse
            }
            let page = try #require(query.first { $0.name == "page" }?.value)
            let ids = page == "0" ? 1...100 : 101...101
            let points = ids.map { ["id": String($0), "serverName": "cache.example.org.other.example", "name": "Point \($0)"] }
            return try JSONSerialization.data(withJSONObject: ["totalCount": 101, "results": points])
        }
        let report = try await inspector.inspect(target)
        #expect(report.points.isEmpty)
        #expect(report.segmentProblem == nil)
    }

    private static func data(_ text: String) -> Data { Data(text.utf8) }

    private static func segment(id: Int, point: String) -> Data {
        data("""
        {"network_segment":{"id":\(id),"name":"Segment \(id)","starting_address":"192.0.2.10",
         "ending_address":"192.0.2.50","distribution_point":"\(point)"}}
        """)
    }
}
