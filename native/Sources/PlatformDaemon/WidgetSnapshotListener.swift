import CacheTransfer
import Foundation
import PlatformIPC
import Synchronization

/// The desktop extension has a dedicated read-only interface. Only the signed
/// widget can connect, and the response contains aggregate telemetry.
final class WidgetSnapshotListener: NSObject, NSXPCListenerDelegate, WidgetSnapshotProtocol {
    private let listener: NSXPCListener
    private let preferences: CachePreferences
    private let monitor: CacheStatusMonitor
    private let observations: ObservabilityStore
    private let snapshots = Mutex<[Int: WidgetSnapshot]>([:])

    init(team: String, preferences: CachePreferences, monitor: CacheStatusMonitor, observations: ObservabilityStore) throws {
        self.preferences = preferences
        self.monitor = monitor
        self.observations = observations
        listener = NSXPCListener(machServiceName: WidgetMetrics.serviceName)
        super.init()
        listener.setConnectionCodeSigningRequirement(try PeerRequirement.developer(team: team, identifier: WidgetMetrics.bundleIdentifier))
        listener.delegate = self
    }

    func resume() { listener.resume() }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: WidgetSnapshotProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func readWidgetSnapshot(hours: Int, reply: @escaping @Sendable (Data?) -> Void) {
        guard hours == 1 || hours == 24 else {
            reply(nil)
            return
        }
        let snapshot = snapshots.withLock { cache -> WidgetSnapshot? in
            let now = Date.now
            if let recent = cache[hours], (0..<30).contains(now.timeIntervalSince(recent.interval.end)) { return recent }
            let root = preferences.confirmedCacheRoot()
            let fresh = try? observations.widgetSnapshot(hours: hours, cacheRoot: root, current: monitor.snapshot, now: now)
            cache[hours] = fresh
            return fresh
        }
        reply(snapshot.flatMap { try? JSONEncoder().encode($0) })
    }
}
