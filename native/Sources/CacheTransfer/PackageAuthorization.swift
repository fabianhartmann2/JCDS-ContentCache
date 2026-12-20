import Foundation
import OSLog
import PlatformIPC
import Synchronization

public enum PackageAuthorization: Equatable, Sendable {
    case allowed, challenge, rejected, unavailable
    case verifyingRotation(UUID)
}

public struct PackageDownloadAuthorization: Sendable {
    let check: @Sendable ([String]) -> PackageAuthorization
    let confirm: @Sendable (UUID) -> Void

    public init(check: @escaping @Sendable ([String]) -> PackageAuthorization,
                confirm: @escaping @Sendable (UUID) -> Void) {
        self.check = check
        self.confirm = confirm
    }
}

final class DownloadAuthenticationEvents: Sendable {
    private struct Attempts {
        var challenges = 0
        var rejected = 0
        var firstRejectedIP: String?
        var nextReport = ContinuousClock.now + .seconds(30)
    }

    private let attempts = Mutex(Attempts())
    private let observations: ObservabilityStore?
    private let readDebug: @Sendable () -> Bool

    init(observations: ObservabilityStore?, readDebug: @escaping @Sendable () -> Bool) {
        self.observations = observations
        self.readDebug = readDebug
    }

    func record(_ result: PackageAuthorization, peer: String?) {
        attempts.withLock { attempts in
            switch result {
            case .challenge: attempts.challenges += 1
            case .rejected:
                if attempts.rejected == 0, peer != nil, readDebug() {
                    attempts.firstRejectedIP = peer
                }
                attempts.rejected += 1
            case .allowed, .verifyingRotation, .unavailable: break
            }
        }
    }

    func flush(force: Bool = false) {
        let report = attempts.withLock { attempts -> Attempts? in
            guard force || ContinuousClock.now >= attempts.nextReport else { return nil }
            let report = attempts
            attempts = Attempts()
            return report
        }
        guard let report else { return }
        if report.challenges > 0 {
            emit("Download-Anmeldung angefordert", count: report.challenges, level: .success)
        }
        if report.rejected > 0 {
            let ip = report.firstRejectedIP.flatMap { readDebug() ? $0 : nil }
            emit("Download-Anmeldung abgelehnt", count: report.rejected, level: .warning, sampleIP: ip)
        }
    }

    private func emit(_ title: String, count: Int, level: EventLevel, sampleIP: String? = nil) {
        var event = ObservedEvent(kind: .service, level: level, title: title)
        event.downloadAuthenticationEvent = true
        event.occurrences = count
        event.status = 401
        if let sampleIP {
            event.clientIP = sampleIP
            event.note = "Client-IP der ersten Ablehnung im Intervall"
        }
        if let observations { observations.record(event) }
        else {
            let logger = Logger(subsystem: "ch.appfruit.jcds-cache.events", category: "authentication")
            logger.notice("status=401 count=\(count, privacy: .public) message=\(title, privacy: .public)")
        }
    }
}
