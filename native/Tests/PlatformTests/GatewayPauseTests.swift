import Foundation
import NIOCore
import Security
import Testing
@testable import CacheTransfer

struct GatewayPauseTests {
    @Test(arguments: [true, false])
    func pauseClosesListeningSocketAndDrainsOnlyAdmittedRequests(finishesInTime: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-pause-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("gateway.keychain").path
        let password = UUID().uuidString
        var keychain: SecKeychain?
        #expect(password.withCString {
            SecKeychainCreate(path, UInt32(password.utf8.count), $0, false, nil, &keychain)
        } == errSecSuccess)
        let created = try #require(keychain)
        defer { SecKeychainDelete(created) }
        let identity = LocalTLSIdentity(keychainPath: path, directory: directory.appendingPathComponent("tls").path)
        let certificate = try identity.bootstrap(hostname: nil, dns: [], address: "127.0.0.1")
        let tls = try GatewayTLS(certificateSHA256: GatewayTLS.hash(certificate), certificateBundlePEMBase64: nil)
            .options(keychainPath: path)
        let trust = FixtureTrust(certificate: SecCertificateCopyData(certificate) as Data)

        let control = GatewayListenerControl()
        let (ports, portSender) = AsyncStream<Int>.makeStream()
        let (started, startSender) = AsyncStream<Void>.makeStream()
        let (release, releaseSender) = AsyncStream<Void>.makeStream()
        let listener = Task {
            defer { portSender.finish() }
            try await HTTPTransport.serve(at: SocketAddress(ipAddress: "127.0.0.1", port: 0), tls: tls, control: control, onReady: {
                if let port = $0.port { portSender.yield(port) }
            }) { _, writer in
                try await HTTPTransport.sendHead(.ok, length: 2, headers: [:], to: writer)
                try await writer.write(.body(.byteBuffer(ByteBuffer(string: "a"))))
                startSender.yield()
                for await _ in release { break }
                try await writer.write(.body(.byteBuffer(ByteBuffer(string: "b"))))
                try await writer.write(.end(nil))
            }
        }
        defer {
            releaseSender.finish()
            control.stop(grace: .zero)
        }
        var addresses = ports.makeAsyncIterator()
        let port = try #require(await addresses.next())
        let url = try #require(URL(string: "https://127.0.0.1:\(port)/packages/Example.pkg"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        let client = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
        defer { client.invalidateAndCancel() }

        let active = Task { try await client.data(from: url).0 }
        defer { active.cancel() }
        var admitted = started.makeAsyncIterator()
        let timeout = Task {
            try await Task.sleep(for: .seconds(4))
            startSender.finish()
        }
        defer { timeout.cancel() }
        guard await admitted.next() != nil else {
            Issue.record("The original request did not start.")
            return
        }

        control.stop(grace: finishesInTime ? .seconds(2) : .milliseconds(500))
        try await Task.sleep(for: .milliseconds(100))
        let newClient = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
        defer { newClient.invalidateAndCancel() }
        do {
            _ = try await newClient.data(from: url)
            Issue.record("A new request connected while the listener was paused.")
        } catch let error as URLError {
            #expect(error.code == .cannotConnectToHost)
        }
        if finishesInTime {
            releaseSender.yield()
            #expect(try await active.value == Data("ab".utf8))
        } else {
            do {
                _ = try await active.value
                Issue.record("The client received a complete response after its grace period.")
            } catch let error as URLError {
                #expect(error.code == .networkConnectionLost)
            }
        }
        try await listener.value
    }
}

private final class FixtureTrust: NSObject, URLSessionDelegate {
    let certificate: Data

    init(certificate: Data) { self.certificate = certificate }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = challenge.protectionSpace.serverTrust,
              let anchor = SecCertificateCreateWithData(nil, certificate as CFData),
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
