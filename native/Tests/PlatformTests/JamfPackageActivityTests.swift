@testable import CacheTransfer
import Foundation
import PlatformIPC
import Synchronization
import Testing

struct JamfPackageActivityTests {
    @Test func packageRequestsReportCatalogAndURLResultsWithTokenReuse() async throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-u", "-c", """
            import http.server, json

            class Jamf(http.server.BaseHTTPRequestHandler):
                token_requests = 0

                def reply(self, status, payload=None):
                    data = json.dumps(payload).encode() if payload is not None else b''
                    self.send_response(status)
                    self.send_header('Content-Length', str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)

                def do_POST(self):
                    if self.path != '/api/v1/oauth/token':
                        return self.reply(404)
                    Jamf.token_requests += 1
                    self.reply(200, {'access_token': str(Jamf.token_requests), 'expires_in': 300})

                def do_GET(self):
                    token = self.headers.get('Authorization')
                    if self.path == '/api/v1/jcds/files':
                        return self.reply(200, [{'fileName': name, 'length': 1, 'sha3': 'a' * 128}
                            for name in ('First.pkg', 'Refresh.pkg', 'Denied.pkg')])
                    if self.path.endswith('/Refresh.pkg') and token == 'Bearer 1':
                        return self.reply(401)
                    if self.path.endswith('/Denied.pkg'):
                        return self.reply(403)
                    self.reply(200, {'uri': f'http://127.0.0.1:{self.server.server_port}/object'})

            server = http.server.HTTPServer(('127.0.0.1', 0), Jamf)
            print(server.server_port, flush=True)
            server.serve_forever()
            """]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let port = try #require(Int(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        let base = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let connection = try JamfConnection(baseURL: base, clientID: "fixture", tokenPath: "/api/v1/oauth/token",
                                            allowedHosts: ["127.0.0.1"], fixture: true)
        let observations = Mutex<[JamfPackageActivity]>([])
        let client = JamfClient(config: connection, observePackageRequest: { observation in
            observations.withLock { $0.append(observation) }
        }, readSecret: { "fixture" })

        #expect(try await client.resolve("First.pkg") != nil)
        #expect(try await client.resolve("Refresh.pkg") != nil)
        await #expect(throws: JamfAPIError.credentials) { try await client.resolve("Denied.pkg") }
        try await client.verifyAuthentication()

        let requests = observations.withLock { $0 }
        #expect(requests.map(\.operation) == [.catalog, .packageURL, .packageURL, .packageURL])
        #expect(requests.map(\.result) == [.succeeded, .succeeded, .succeeded, .accessDenied])
        #expect(requests.map(\.authentication) == [.requestedToken, .reusedToken, .requestedToken, .reusedToken])
    }
}
