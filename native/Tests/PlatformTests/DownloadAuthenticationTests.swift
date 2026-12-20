import Foundation
import PlatformIPC
import Synchronization
import Testing
@testable import PlatformDaemon
@testable import CacheTransfer

private final class AuthenticationFixture: Sendable {
    struct Values {
        var item: DownloadCredentialRecord?
        var provisioned = false
        var local = false
        var forced = false
        var managed: Bool?
        var storageFailure = false
        var events: [ObservedEvent] = []
    }

    let values = Mutex(Values())

    func makeController() -> DownloadAuthentication {
        DownloadAuthentication(storage: .init(read: { [self] in
            try values.withLock {
                if $0.storageFailure { throw DownloadAuthenticationReply.Problem.keychain }
                return $0.item
            }
        }, write: { [self] item in
            try values.withLock {
                if $0.storageFailure { throw DownloadAuthenticationReply.Problem.keychain }
                $0.item = item
            }
        }, wasProvisioned: { [self] in values.withLock { $0.provisioned } },
            markProvisioned: { [self] in values.withLock { $0.provisioned = true } }),
            readPolicy: { [self] in values.withLock { .init(localRequired: $0.local, isManaged: $0.forced, managedRequired: $0.managed) } },
            writeRequirement: { [self] required in
                try values.withLock {
                    if $0.forced { throw CacheSettingsError.managed }
                    $0.local = required
                }
            }, log: { [self] event in values.withLock { $0.events.append(event) } })
    }

    static func header(_ credential: DownloadCredential) -> String {
        "Basic " + Data("\(credential.username):\(credential.password)".utf8).base64EncodedString()
    }
}

@Test func stagedDownloadAuthenticationRespectsManagedPolicyAndFailsClosed() throws {
    let fixture = AuthenticationFixture()
    let auth = fixture.makeController()
    auth.reconcile()
    #expect(auth.authorize([]) == .allowed)
    #expect(throws: DownloadAuthenticationReply.Problem.invalidState) { try auth.perform(.require) }

    let credential = try #require(auth.perform(.generate).credential)
    #expect(try auth.perform(.reveal).credential == credential)
    #expect(auth.authorize([]) == .allowed)
    _ = try auth.perform(.require)
    let header = AuthenticationFixture.header(credential)
    #expect(auth.authorize([]) == .challenge)
    #expect(auth.authorize([header, header]) == .rejected)
    #expect(auth.authorize(["Basic wrong"]) == .rejected)
    #expect(auth.authorize([header]) == .allowed)

    fixture.values.withLock { $0.forced = true; $0.managed = false }
    auth.reconcile()
    #expect(auth.authorize([]) == .allowed)
    #expect(throws: DownloadAuthenticationReply.Problem.managed) { try auth.perform(.require) }

    fixture.values.withLock { $0.managed = nil }
    auth.reconcile()
    #expect(auth.status.blocksPackages)
    #expect(auth.authorize([header]) == .unavailable)
    fixture.values.withLock { $0.forced = false }
    auth.reconcile()
    #expect(auth.authorize([header]) == .allowed)

    fixture.values.withLock { $0.storageFailure = true }
    auth.reconcile()
    #expect(auth.authorize([header]) == .unavailable)
    fixture.values.withLock { $0.storageFailure = false; $0.item = nil }
    auth.reconcile()
    #expect(auth.status.credentials == .missing)
    #expect(auth.authorize([header]) == .unavailable)
    #expect(fixture.values.withLock { $0.item == nil })
}

@Test func managedBootstrapAndRotationUseStablePairsAcrossGatewayRestarts() throws {
    let fixture = AuthenticationFixture()
    fixture.values.withLock { $0.forced = true; $0.managed = true }
    let started = Date()
    let first = fixture.makeController()
    first.reconcile(at: started)
    let original = try #require(first.perform(.reveal, at: started).credential)
    let originalHeader = AuthenticationFixture.header(original)

    _ = try first.perform(.prepareRotation, at: started)
    let replacement = try #require(first.perform(.revealReplacement, at: started).credential)
    let replacementHeader = AuthenticationFixture.header(replacement)
    #expect(original.username != replacement.username)
    #expect(original.password != replacement.password)
    #expect(first.authorize([replacementHeader], at: started) == .rejected)
    _ = try first.perform(.beginRotation, at: started)

    let restored = fixture.makeController()
    let during = started.addingTimeInterval(10)
    restored.reconcile(at: during)
    #expect(restored.authorize([originalHeader], at: during) == .allowed)
    let rotation = try #require(fixture.values.withLock { $0.item?.previous?.rotationID })
    #expect(restored.authorize([replacementHeader], at: during) == .verifyingRotation(rotation))
    #expect(throws: DownloadAuthenticationReply.Problem.verificationRequired) {
        try restored.perform(.finishRotation, at: during)
    }
    restored.confirmRotation(UUID(), at: during)
    #expect(restored.status.replacementVerifiedAt == nil)
    restored.confirmRotation(rotation, at: during)
    let restartedAfterProof = fixture.makeController()
    restartedAfterProof.reconcile(at: during)
    #expect(restartedAfterProof.status.replacementVerifiedAt == during)
    #expect(restartedAfterProof.authorize([replacementHeader], at: during) == .allowed)
    let expired = started.addingTimeInterval(DownloadAuthentication.overlap)
    #expect(restored.authorize([originalHeader], at: expired) == .rejected)
    #expect(restored.authorize([replacementHeader], at: expired) == .allowed)
    restartedAfterProof.reconcile(at: expired)
    #expect(fixture.values.withLock { $0.item?.previous == nil })
    #expect(restartedAfterProof.status.lastRotation == .init(outcome: .expired, endedAt: expired, verifiedAt: during))

    _ = try restored.perform(.prepareRotation, at: expired)
    let emergency = try #require(restored.perform(.revealReplacement, at: expired).credential)
    _ = try restored.perform(.replaceImmediately, at: expired)
    #expect(restored.authorize([replacementHeader], at: expired) == .rejected)
    #expect(restored.authorize([AuthenticationFixture.header(emergency)], at: expired) == .allowed)

    let events = fixture.values.withLock { $0.events }
    #expect(events.contains { $0.title.contains("Übergangsfrist abgelaufen") })
    let eventJSON = String(decoding: try JSONEncoder().encode(events), as: UTF8.self)
    for credential in [original, replacement, emergency] {
        #expect(!eventJSON.contains(credential.username))
        #expect(!eventJSON.contains(credential.password))
    }
}

@Test func confirmedRotationCanBeFinishedEarly() throws {
    let fixture = AuthenticationFixture()
    fixture.values.withLock { $0.forced = true; $0.managed = true }
    let auth = fixture.makeController()
    let old = try #require(auth.perform(.reveal).credential)
    let replacement = try #require(auth.perform(.prepareRotation).credential)
    _ = try auth.perform(.beginRotation)
    let tag = try #require(fixture.values.withLock { $0.item?.previous?.rotationID })
    let confirmed = Date()
    let revoked = confirmed.addingTimeInterval(1)
    auth.confirmRotation(tag, at: confirmed)
    _ = try auth.perform(.finishRotation, at: revoked)
    let restarted = fixture.makeController()
    restarted.reconcile()
    #expect(restarted.status.overlapEnds == nil)
    #expect(restarted.status.lastRotation == .init(outcome: .revoked, endedAt: revoked, verifiedAt: confirmed))
    _ = try restarted.perform(.prepareRotation)
    _ = try restarted.perform(.discardReplacement)
    #expect(restarted.status.lastRotation == .init(outcome: .revoked, endedAt: revoked, verifiedAt: confirmed))
    #expect(auth.authorize([AuthenticationFixture.header(old)]) == .rejected)
    #expect(auth.authorize([AuthenticationFixture.header(replacement)]) == .allowed)
}

@Test func expiredRotationRecordsMissingVerificationAcrossRestart() throws {
    let fixture = AuthenticationFixture()
    fixture.values.withLock { $0.forced = true; $0.managed = true }
    let auth = fixture.makeController()
    let started = Date()
    let expired = started.addingTimeInterval(DownloadAuthentication.overlap)
    let old = try #require(auth.perform(.reveal, at: started).credential)
    let replacement = try #require(auth.perform(.prepareRotation, at: started).credential)
    _ = try auth.perform(.beginRotation, at: started)
    auth.reconcile(at: expired)

    let restarted = fixture.makeController()
    restarted.reconcile(at: expired)
    #expect(restarted.status.lastRotation == .init(outcome: .expired, endedAt: expired, verifiedAt: nil))
    #expect(restarted.authorize([AuthenticationFixture.header(old)], at: expired) == .rejected)
    #expect(restarted.authorize([AuthenticationFixture.header(replacement)], at: expired) == .allowed)
}

@Test func excludedAuthenticationRequestsNeverEnterPackageTraffic() {
    let traffic = GatewayTraffic()
    let rejected = MeasuredResponse(headOnly: false, hasRange: false)
    rejected.excludeFromPackageMetrics()
    traffic.record(rejected)
    #expect(traffic.live().history.isEmpty)
}
