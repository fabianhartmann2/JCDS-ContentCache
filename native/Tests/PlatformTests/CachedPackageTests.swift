import Foundation
import PlatformIPC
import Testing
@testable import CacheTransfer

struct CachedPackageTests {
    @Test func inspectionDoesNotChangeAccessTimeAndRemovalRefreshesObservedInventory() throws {
        try withCache { cache, directory in
            let first = try publish("First.pkg", bytes: 18, to: cache)
            _ = try publish("Second.pkg", bytes: 24, to: cache)
            let now = Date()
            let observations = try ObservabilityStore(directory: directory.path)
            let before = try observations.query(.init(hours: 1), policy: .standard, cacheRoot: cache.root, now: now)
            #expect(before.snapshot?.cachedPackageBytes == 42)

            let details = try #require(try cache.cachedPackageDetails(named: first.name))
            let repeated = try #require(try cache.cachedPackageDetails(named: first.name))
            #expect(details.sha3 == first.sha3)
            #expect(details.sizeBytes == 18)
            #expect(details.publishedAt != nil)
            #expect(details.lastAccessAt == repeated.lastAccessAt)
            #expect(details.identity == repeated.identity)

            let (_, reader) = try #require(try cache.openCached(name: first.name))
            #expect(throws: CachedPackageError.busy) { try cache.removeCachedPackage(details.identity) }
            #expect(try reader.readToEnd() == Data(repeating: 1, count: 18))
            try reader.close()

            #expect(try cache.removeCachedPackage(details.identity) == 18)
            #expect(try cache.cachedPackageDetails(named: first.name) == nil)
            #expect(try cache.openCached(name: first.name) == nil)
            #expect(try cache.cachedPackageDetails(named: "Second.pkg")?.sizeBytes == 24)
            let after = try observations.query(.init(hours: 1), policy: .standard, cacheRoot: cache.root, now: now)
            #expect(after.snapshot?.cachedPackageBytes == 24)
            #expect(after.snapshot?.cachedPackages == 1)
        }
    }

    @Test func staleConfirmationCannotRemoveAReplacementFile() throws {
        try withCache { cache, _ in
            let name = "Repeated.pkg"
            _ = try publish(name, bytes: 33, to: cache)
            let stale = try #require(try cache.cachedPackageDetails(named: name))
            _ = try cache.removeCachedPackage(stale.identity)
            #expect(throws: CachedPackageError.changed) { try cache.removeCachedPackage(stale.identity) }

            _ = try publish(name, bytes: 33, to: cache)
            let current = try #require(try cache.cachedPackageDetails(named: name))
            #expect(current.identity != stale.identity)
            #expect(throws: CachedPackageError.changed) { try cache.removeCachedPackage(stale.identity) }
            #expect(try cache.cachedPackageDetails(named: name)?.identity == current.identity)
            #expect(throws: CachedPackageError.invalidPackage) {
                try cache.removeCachedPackage(.init(name: "../Repeated.pkg", instance: current.identity.instance))
            }
        }
    }

    private func publish(_ name: String, bytes: Int, to store: CacheStore) throws -> PackageSpec {
        let package = try PackageSpec(name: name, length: Int64(bytes), sha3: String(repeating: "a", count: 128))
        let id = UUID()
        let output = try store.createPart(id)
        try output.write(contentsOf: Data(repeating: 1, count: bytes))
        try output.close()
        try store.publish(id, as: package)
        return package
    }

    private func withCache(_ test: (CacheStore, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-package-management-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try CacheStore(root: directory.appendingPathComponent("Cache").path)
        try test(cache, directory)
    }
}
