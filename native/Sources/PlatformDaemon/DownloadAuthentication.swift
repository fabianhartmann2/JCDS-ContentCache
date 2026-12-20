import CacheTransfer
import CryptoKit
import Foundation
import OSLog
import PlatformIPC
import Security
import Synchronization

struct DownloadCredentialRecord: Codable, Sendable {
    struct Previous: Codable, Sendable {
        let credential: DownloadCredential
        let expires: Date
        var rotationID: UUID?
        var verifiedAt: Date?

        var expiration: DownloadAuthenticationStatus.RotationCompletion {
            .init(outcome: .expired, endedAt: expires, verifiedAt: verifiedAt)
        }
    }

    var active: DownloadCredential
    var replacement: DownloadCredential?
    var previous: Previous?
    var lastRotation: DownloadAuthenticationStatus.RotationCompletion?
}

final class DownloadAuthentication: Sendable {
    struct Storage: Sendable {
        let read: @Sendable () throws -> DownloadCredentialRecord?
        let write: @Sendable (DownloadCredentialRecord) throws -> Void
        let wasProvisioned: @Sendable () -> Bool
        let markProvisioned: @Sendable () throws -> Void
    }

    private struct State {
        var policy = DownloadAuthenticationPolicy(localRequired: false, isManaged: false, managedRequired: nil)
        var credentials: DownloadAuthenticationStatus.CredentialState = .notGenerated
        var record: DownloadCredentialRecord?
        var expiryWarning: Date?
        var verificationWarning: UUID?

        func status(at now: Date) -> DownloadAuthenticationStatus {
            let overlap = record?.previous.flatMap { $0.expires > now ? $0 : nil }
            let expired = record?.previous.flatMap { $0.expires <= now ? $0.expiration : nil }
            return .init(policy: policy, credentials: credentials, replacementPrepared: record?.replacement != nil,
                         overlapEnds: overlap?.expires, replacementVerifiedAt: overlap?.verifiedAt,
                         lastRotation: expired ?? record?.lastRotation)
        }
    }

    private struct Admission: Sendable {
        let policy: DownloadAuthenticationPolicy
        let active: SHA256.Digest?
        let previous: SHA256.Digest?
        let expires: Date?
        let verificationID: UUID?

        init(_ state: State) {
            policy = state.policy
            active = state.record.map { DownloadAuthentication.digest($0.active) }
            previous = state.record?.previous.map { DownloadAuthentication.digest($0.credential) }
            expires = state.record?.previous?.expires
            verificationID = state.record?.previous.flatMap { $0.verifiedAt == nil ? $0.rotationID : nil }
        }
    }

    static let overlap: TimeInterval = 3_600
    private let state = Mutex(State())
    private let admission = Mutex(Admission(State()))
    private let storage: Storage
    private let readPolicy: @Sendable () -> DownloadAuthenticationPolicy
    private let writeRequirement: @Sendable (Bool) throws -> Void
    private let log: @Sendable (ObservedEvent) -> Void

    init(storage: Storage, readPolicy: @escaping @Sendable () -> DownloadAuthenticationPolicy,
         writeRequirement: @escaping @Sendable (Bool) throws -> Void,
         log: @escaping @Sendable (ObservedEvent) -> Void) {
        self.storage = storage
        self.readPolicy = readPolicy
        self.writeRequirement = writeRequirement
        self.log = log
    }

    convenience init(preferences: CachePreferences, executable: String, observations: ObservabilityStore?) {
        let service = "ch.appfruit.JCDSAssetCache.PackageDownloads"
        let account = "CacheDownloadCredentials"
        self.init(storage: .init(read: {
            guard let data = try SystemCredentialKeychain.read(service: service, account: account) else { return nil }
            return try JSONDecoder().decode(DownloadCredentialRecord.self, from: data)
        }, write: { record in
            try SystemCredentialKeychain.store(JSONEncoder().encode(record), service: service, account: account, executable: executable)
        }, wasProvisioned: { preferences.downloadCredentialsWereProvisioned() },
            markProvisioned: { try preferences.markDownloadCredentialsProvisioned() }),
            readPolicy: { preferences.downloadAuthenticationPolicy() },
            writeRequirement: { try preferences.setDownloadAuthenticationRequired($0) },
            log: { event in
                if let observations { observations.record(event) }
                else {
                    let logger = Logger(subsystem: "ch.appfruit.jcds-cache.events", category: "authentication")
                    logger.log(level: event.level == .error ? .error : .default, "\(event.title, privacy: .public)")
                }
            })
    }

    var status: DownloadAuthenticationStatus { state.withLock { $0.status(at: .now) } }

    func reconcile(at now: Date = .now) {
        state.withLock { state in
            refresh(&state, at: now)
            publish(state)
        }
    }

    func perform(_ action: DownloadAuthenticationAction, at now: Date = .now) throws -> DownloadAuthenticationReply {
        try state.withLock { state in
            defer { publish(state) }
            refresh(&state, at: now)
            let credential = try perform(action, state: &state, at: now)
            return .init(status: state.status(at: now), credential: credential)
        }
    }

    private func perform(_ action: DownloadAuthenticationAction, state: inout State, at now: Date) throws -> DownloadCredential? {
        typealias Problem = DownloadAuthenticationReply.Problem
        switch action {
        case .require, .disable:
            guard !state.policy.isManaged else { throw Problem.managed }
            let required = action == .require
            guard !required || state.credentials == .available else { throw Problem.invalidState }
            do { try writeRequirement(required) }
            catch CacheSettingsError.managed { throw Problem.managed }
            catch { throw Problem.unavailable }
            updatePolicy(&state)
        case .generate:
            guard state.credentials == .notGenerated || state.credentials == .missing else { throw Problem.invalidState }
            do {
                try generate(&state)
                return state.record?.active
            } catch {
                record("Download-Zugangsdaten konnten nicht gespeichert werden", level: .error)
                throw Problem.keychain
            }
        case .reveal:
            guard let record = state.record else { throw Problem.invalidState }
            return record.active
        case .revealReplacement:
            guard let replacement = state.record?.replacement else { throw Problem.invalidState }
            return replacement
        default:
            guard var record = state.record else { throw Problem.invalidState }
            let message = try updateRotation(&record, action: action, at: now)
            do { try storage.write(record) }
            catch {
                self.record("Rotation konnte nicht im Systemschlüsselbund gespeichert werden", level: .error)
                throw Problem.keychain
            }
            state.record = record
            self.record(message)
            if action == .prepareRotation { return record.replacement }
        }
        return nil
    }

    private func updateRotation(_ record: inout DownloadCredentialRecord, action: DownloadAuthenticationAction,
                                at now: Date) throws -> String {
        typealias Problem = DownloadAuthenticationReply.Problem
        switch action {
        case .prepareRotation:
            guard record.replacement == nil, (record.previous?.expires ?? .distantPast) <= now else { throw Problem.invalidState }
            if let previous = record.previous { record.lastRotation = previous.expiration }
            record.previous = nil
            do { record.replacement = try Self.generatePair() }
            catch { throw Problem.keychain }
            return "Rotation der Download-Zugangsdaten vorbereitet"
        case .discardReplacement:
            guard record.replacement != nil else { throw Problem.invalidState }
            record.replacement = nil
            return "Vorbereitete Download-Zugangsdaten verworfen"
        case .beginRotation, .replaceImmediately:
            guard let replacement = record.replacement else { throw Problem.invalidState }
            record.previous = action == .beginRotation
                ? .init(credential: record.active, expires: now.addingTimeInterval(Self.overlap), rotationID: UUID()) : nil
            record.active = replacement
            record.replacement = nil
            if action == .replaceImmediately {
                record.lastRotation = .init(outcome: .replacedImmediately, endedAt: now, verifiedAt: nil)
            }
            return action == .beginRotation ? "Rotation mit einstündiger Übergangsfrist begonnen" : "Download-Zugangsdaten sofort ersetzt"
        case .finishRotation:
            guard let previous = record.previous, previous.expires > now else { throw Problem.invalidState }
            guard let verified = previous.verifiedAt else { throw Problem.verificationRequired }
            record.lastRotation = .init(outcome: .revoked, endedAt: now, verifiedAt: verified)
            record.previous = nil
            return "Alte Download-Zugangsdaten widerrufen"
        default: throw Problem.invalidState
        }
    }

    private func refresh(_ state: inout State, at now: Date) {
        updatePolicy(&state)
        let previousState = state.credentials
        do {
            let stored = try storage.read()
            state.record = stored
            state.credentials = stored == nil ? (storage.wasProvisioned() ? .missing : .notGenerated) : .available
        } catch {
            state.record = nil
            state.credentials = .unavailable
        }

        if state.policy.required, !state.policy.invalidProfile, state.credentials == .notGenerated {
            do { try generate(&state) }
            catch { state.credentials = .unavailable }
        }
        if state.credentials != previousState {
            if state.credentials == .unavailable {
                record("Systemschlüsselbund für Download-Zugangsdaten nicht verfügbar", level: .error)
            } else if state.credentials == .missing {
                record("Download-Zugangsdaten fehlen im Systemschlüsselbund", level: .error)
            }
        }
        if var item = state.record, let end = item.previous?.expires, end > now, item.previous?.rotationID == nil {
            // A grace period started by 0.5.45 can still be verified after upgrading.
            item.previous?.rotationID = UUID()
            if (try? storage.write(item)) != nil { state.record = item }
        }
        if var item = state.record, let previous = item.previous, previous.expires <= now {
            item.lastRotation = previous.expiration
            item.previous = nil
            do {
                try storage.write(item)
                state.record = item
                state.expiryWarning = nil
                record("Übergangsfrist abgelaufen · alte Download-Zugangsdaten widerrufen")
            } catch {
                if state.expiryWarning != previous.expires {
                    record("Übergangsfrist abgelaufen · alte Zugangsdaten abgelehnt, Schlüsselbundbereinigung ausstehend", level: .warning)
                    state.expiryWarning = previous.expires
                }
            }
        }
    }

    private func updatePolicy(_ state: inout State) {
        let previous = state.policy
        state.policy = readPolicy()
        if previous != state.policy { publish(state) }
        if state.policy.invalidProfile && !previous.invalidProfile {
            record("Ungültiger MDM-Wert für Download-Anmeldung · Paketabrufe blockiert", level: .error)
        } else if state.policy.required != previous.required || previous.invalidProfile != state.policy.invalidProfile
                    || state.policy.isManaged != previous.isManaged {
            record(state.policy.required ? "Download-Anmeldung erforderlich" : "Download-Anmeldung ausgeschaltet",
                   note: state.policy.isManaged ? "Durch MDM verwaltet" : "Lokal verwaltet")
        }
    }

    private func generate(_ state: inout State) throws {
        let item = try DownloadCredentialRecord(active: Self.generatePair())
        // Mark first so a lost or inaccessible item never causes a silent replacement.
        try storage.markProvisioned()
        try storage.write(item)
        state.record = item
        state.credentials = .available
        record("Download-Zugangsdaten auf diesem Mac erzeugt")
    }

    private func publish(_ state: State) {
        let snapshot = Admission(state)
        admission.withLock { $0 = snapshot }
    }

    func authorize(_ headers: [String], at now: Date = .now) -> PackageAuthorization {
        let snapshot = admission.withLock { $0 }
        guard !snapshot.policy.invalidProfile else { return .unavailable }
        guard snapshot.policy.required else { return .allowed }
        guard let active = snapshot.active else { return .unavailable }
        guard let header = headers.first else { return .challenge }
        guard headers.count == 1, header.utf8.count <= 512,
              let separator = header.firstIndex(of: " "),
              header[..<separator].lowercased() == "basic",
              let data = Data(base64Encoded: String(header[separator...].drop(while: { $0 == " " }))) else {
            return .rejected
        }

        let received = SHA256.hash(data: data)
        if Self.equal(received, active) {
            if let id = snapshot.verificationID, let expires = snapshot.expires, expires > now {
                return .verifyingRotation(id)
            }
            return .allowed
        }
        if let previous = snapshot.previous, let expires = snapshot.expires,
           expires > now, Self.equal(received, previous) { return .allowed }
        return .rejected
    }

    var packageAuthorization: PackageDownloadAuthorization {
        .init(check: { [self] in authorize($0) }, confirm: { [self] in confirmRotation($0) })
    }

    func confirmRotation(_ id: UUID, at now: Date = .now) {
        state.withLock { state in
            guard state.policy.required, !state.policy.invalidProfile,
                  var item = state.record, var previous = item.previous, previous.rotationID == id,
                  previous.verifiedAt == nil, now < previous.expires else { return }
            previous.verifiedAt = now
            item.previous = previous
            do {
                try storage.write(item)
                state.record = item
                state.verificationWarning = nil
                publish(state)
                record("Vollständiger Paketabruf mit den neuen Download-Zugangsdaten bestätigt")
            } catch {
                if state.verificationWarning != id {
                    record("Bestätigung der Download-Rotation konnte nicht gespeichert werden", level: .error)
                    state.verificationWarning = id
                }
            }
        }
    }

    private static func digest(_ credential: DownloadCredential) -> SHA256.Digest {
        SHA256.hash(data: Data("\(credential.username):\(credential.password)".utf8))
    }

    private static func equal(_ lhs: SHA256.Digest, _ rhs: SHA256.Digest) -> Bool {
        zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func generatePair() throws -> DownloadCredential {
        func random(_ count: Int) throws -> Data {
            var data = Data(count: count)
            let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
            guard status == errSecSuccess else { throw DownloadAuthenticationReply.Problem.keychain }
            return data
        }
        let username = try random(12).map { String(format: "%02x", $0) }.joined()
        let password = try random(24).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        return .init(username: username, password: password)
    }

    private func record(_ title: String, level: EventLevel = .success, note: String? = nil) {
        var event = ObservedEvent(kind: .service, level: level, title: title)
        event.downloadAuthenticationEvent = true
        event.note = note
        log(event)
    }
}

#if DEBUG
extension DownloadAuthentication {
    static func fixtureValidator(keychainPath: String) throws -> PackageDownloadAuthorization? {
        guard let input = ProcessInfo.processInfo.environment["JCDS_FIXTURE_DOWNLOAD_PAIR"] else { return nil }
        func decodePair(_ value: String) throws -> DownloadCredential {
            let pair = value.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { throw POSIXError(.EINVAL) }
            return .init(username: String(pair[0]), password: String(pair[1]))
        }
        guard let executable = Bundle.main.executableURL?.path else { throw POSIXError(.EINVAL) }
        var item = DownloadCredentialRecord(active: try decodePair(input))
        if let previous = ProcessInfo.processInfo.environment["JCDS_FIXTURE_DOWNLOAD_PREVIOUS_PAIR"] {
            item.previous = try .init(credential: decodePair(previous), expires: .now.addingTimeInterval(overlap), rotationID: UUID())
        }
        let service = "JCDSServiceFixture"
        let account = "Downloads"
        let save: @Sendable (DownloadCredentialRecord) throws -> Void = {
            try SystemCredentialKeychain.store(JSONEncoder().encode($0), service: service, account: account,
                                              executable: executable, keychainPath: keychainPath)
        }
        try save(item)
        let authentication = DownloadAuthentication(storage: .init(read: {
            let data = try SystemCredentialKeychain.read(service: service, account: account, keychainPath: keychainPath)
            return try data.map { try JSONDecoder().decode(DownloadCredentialRecord.self, from: $0) }
        }, write: save, wasProvisioned: { true }, markProvisioned: { throw POSIXError(.EPERM) }),
            readPolicy: { .init(localRequired: true, isManaged: false, managedRequired: nil) },
            writeRequirement: { _ in throw POSIXError(.EPERM) }, log: { event in
                if event.title == "Vollständiger Paketabruf mit den neuen Download-Zugangsdaten bestätigt" {
                    FileHandle.standardError.write(Data((event.title + "\n").utf8))
                }
            })
        authentication.reconcile()
        guard authentication.status.credentials == .available else { throw POSIXError(.EIO) }
        return authentication.packageAuthorization
    }
}
#endif
