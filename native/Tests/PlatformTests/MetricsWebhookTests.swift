import Foundation
import NIOHTTP1
import PlatformIPC
import Synchronization
import Testing
@testable import CacheTransfer

struct MetricsWebhookTests {
    @Test func deliveryIsOptInAndRequiresAnExplicitHTTPSReceiver() throws {
        let url = try #require(MetricsWebhookPolicy.endpoint("https://receiver.example/workflows?sig=fixture%2Bsignature"))
        #expect(MetricsWebhookPolicy(values: [:], url: url)?.destination == nil)
        let values: [String: CacheSettingValue] = [
            "metricsWebhookEnabled": .boolean(true),
            "metricsWebhookAllowedHosts": .strings(["Receiver.Example."]),
        ]
        let policy = try #require(MetricsWebhookPolicy(values: values, url: url))
        #expect(policy.interval == 60)
        #expect(policy.destination?.url == url)
        #expect(policy.destination?.attempts == 3)
        #expect(policy.destination?.timeout == 10)
        #expect(policy.destination?.allowPrivateIPs == false)
        #expect(MetricsWebhookPolicy(values: values, url: URL(string: "https://other.example/"))?.destination == nil)
        #expect(MetricsWebhookPolicy.endpoint("http://receiver.example/") == nil)
        #expect(MetricsWebhookPolicy.endpoint("https://user:pass@receiver.example/") == nil)
        #expect(MetricsWebhookPolicy.endpoint("https://receiver.example/#fragment") == nil)

        let signed = values.merging(["metricsWebhookAuthMode": .string("hmac")]) { _, new in new }
        #expect(MetricsWebhookPolicy(values: signed, url: url)?.destination == nil)
        let invalid = values.merging(["metricsWebhookMaxAttempts": .integer(6)]) { _, new in new }
        #expect(MetricsWebhookPolicy(values: invalid, url: url) == nil)
    }

    @Test func signedRequestUsesExactlyThePublishedBytes() {
        let report = Self.report
        let headers = MetricsWebhook.headers(for: report, secret: Data(repeating: 97, count: 32),
                                             now: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(headers.first(name: "X-JCDS-Event-ID") == report.eventID)
        #expect(headers.first(name: "X-JCDS-Timestamp") == "1700000000")
        #expect(headers.first(name: "X-JCDS-Signature") ==
                "sha256=9150d95d66985ccf49a9beefe1bba91d6cffa08387a929ef8636485398b5bf13")
        #expect(MetricsWebhook.headers(for: report, secret: nil).first(name: "X-JCDS-Signature") == nil)
    }

    @Test func retriedReportsKeepTheirIDAndBodyAndRecoveryResetsFailures() async throws {
        let calls = Mutex<[(String?, Data)]>([])
        let reporter = MetricsWebhook { _, headers, body, _ in
            let attempt = calls.withLock { values in
                values.append((headers.first(name: "X-JCDS-Event-ID"), body))
                return values.count
            }
            if attempt <= 2 { throw URLError(.cannotConnectToHost) }
        }
        let destination = MetricsWebhookPolicy.Destination(url: try #require(URL(string: "https://receiver.example/")),
                                                           allowPrivateIPs: false, secretFile: nil, attempts: 2, timeout: 1)
        #expect(reporter.status(for: destination).consecutiveFailures == 0)
        let delivery = MetricsWebhook.Delivery(destination: destination, report: Self.report)
        await reporter.deliver(delivery, isCurrent: { false })
        #expect(calls.withLock { $0.isEmpty })
        await reporter.deliver(delivery, isCurrent: { true })
        let failed = reporter.status(for: destination)
        #expect(failed.webhookEnabled && !failed.previousDeliverySucceeded && failed.consecutiveFailures == 1)
        #expect(calls.withLock { $0.count } == 2)
        await reporter.deliver(delivery, isCurrent: { true })
        let recovered = reporter.status(for: destination)
        #expect(recovered.previousDeliverySucceeded && recovered.consecutiveFailures == 0)
        #expect(calls.withLock { $0.allSatisfy { $0.0 == Self.report.eventID && $0.1 == Self.report.body } })
        #expect(!reporter.status(for: nil).webhookEnabled)
    }

    @Test func privateAddressCanOnlyBeDialedWithExplicitApproval() throws {
        #expect(throws: (any Error).self) { try WebhookTransport.resolve("127.0.0.1", port: 8443, allowPrivateIPs: false) }
        #expect(throws: (any Error).self) { try WebhookTransport.resolve("::ffff:127.0.0.1", port: 8443, allowPrivateIPs: false) }
        let privateAddress = try WebhookTransport.resolve("127.0.0.1", port: 8443, allowPrivateIPs: true)
        #expect(privateAddress.ipAddress == "127.0.0.1")
        #expect(privateAddress.port == 8443)
    }

    @Test func httpsReceiverGetsTheSignedPathAndBodyAndRedirectsAreRejected() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-webhook-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        func openssl(_ arguments: String...) throws {
            let process = Process()
            process.currentDirectoryURL = directory
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try openssl("req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
                    "-subj", "/CN=Webhook Test CA", "-keyout", "root.key", "-out", "root.pem",
                    "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign,cRLSign")
        try openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=localhost",
                    "-keyout", "test.key", "-out", "test.csr")
        let config = "subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n"
        try Data(config.utf8).write(to: directory.appendingPathComponent("test.ext"))
        try openssl("x509", "-req", "-in", "test.csr", "-CA", "root.pem", "-CAkey", "root.key",
                    "-set_serial", "42", "-days", "2", "-extfile", "test.ext", "-out", "test.pem")
        let pem = try String(contentsOf: directory.appendingPathComponent("root.pem"), encoding: .utf8)
        let root = try #require(Data(base64Encoded: pem.split(separator: "\n").filter { !$0.hasPrefix("---") }.joined()))

        let python = Process()
        let output = Pipe()
        python.currentDirectoryURL = directory
        python.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        python.arguments = ["python3", "-u", "-c", """
            import http.server, pathlib, ssl
            class Receiver(http.server.BaseHTTPRequestHandler):
                def do_POST(self):
                    if self.path == '/redirect':
                        self.send_response(307)
                        self.send_header('Location', '/followed')
                        self.end_headers()
                    else:
                        body = self.rfile.read(int(self.headers['Content-Length']))
                        signature = self.headers['X-JCDS-Signature'] or ''
                        pathlib.Path('request').write_bytes(self.path.encode() + b'\\n' + signature.encode() + b'\\n' + body)
                        self.send_response(204)
                        self.end_headers()

            server = http.server.HTTPServer(('127.0.0.1', 0), Receiver)
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain('test.pem', 'test.key')
            tls.set_alpn_protocols(['http/1.1'])
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            print(server.server_port)
            server.serve_forever()
            """]
        python.standardOutput = output
        python.standardError = FileHandle.nullDevice
        try python.run()
        defer { python.terminate(); python.waitUntilExit() }
        let port = try #require(Int(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
                                        .trimmingCharacters(in: .whitespacesAndNewlines)))
        func destination(_ path: String) throws -> MetricsWebhookPolicy.Destination {
            .init(url: try #require(URL(string: "https://127.0.0.1:\(port)" + path)),
                  allowPrivateIPs: true, secretFile: nil, attempts: 1, timeout: 3)
        }

        let headers = MetricsWebhook.headers(for: Self.report, secret: Data(repeating: 97, count: 32))
        let testTarget = try destination("/trigger?sig=foo%2Bbar")
        await #expect(throws: (any Error).self) {
            try await WebhookTransport.post(testTarget, headers: headers, body: Self.report.body, isCurrent: { true })
        }
        let captured = directory.appendingPathComponent("request")
        #expect(!FileManager.default.fileExists(atPath: captured.path))
        try await WebhookTransport.post(testTarget, headers: headers, body: Self.report.body, isCurrent: { true }, trustAnchors: [root])
        var expected = Data(("/trigger?sig=foo%2Bbar\n" + (headers.first(name: "X-JCDS-Signature") ?? "") + "\n").utf8)
        expected.append(Self.report.body)
        #expect(try Data(contentsOf: captured) == expected)
        let redirect = try destination("/redirect")
        await #expect(throws: (any Error).self) {
            try await WebhookTransport.post(redirect, headers: headers, body: Self.report.body,
                                            isCurrent: { true }, trustAnchors: [root])
        }
        #expect(try Data(contentsOf: captured) == expected)
    }

    private static let report = GatewayMetrics.Report(eventID: "fixture-event", body: Data(#"{"schema_version":1}"#.utf8),
                                                      inventoryPolicy: .standard)
}
