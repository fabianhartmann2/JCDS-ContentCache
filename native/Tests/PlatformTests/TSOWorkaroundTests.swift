import Foundation
import Testing
@testable import PlatformDaemon

struct TSOWorkaroundTests {
    @Test func disabledPreferenceLeavesExternallyDisabledTSOAlone() throws {
        var reads = 0
        var writes: [Bool] = []
        var ownership: [Bool] = []
        let result = try TSOWorkaround.reconcile(enabled: false, owned: false, read: {
            reads += 1
            return false
        }, set: { writes.append($0) }, markOwned: { ownership.append($0) })

        #expect(result == nil)
        #expect(reads == 0)
        #expect(writes.isEmpty)
        #expect(ownership.isEmpty)
    }

    @Test func disablingTheWorkaroundRestoresOnlyItsOwnChange() throws {
        var current = true
        var owned = false
        var changes: [String] = []
        func apply(_ enabled: Bool) throws -> TSOWorkaround.Change? {
            try TSOWorkaround.reconcile(enabled: enabled, owned: owned, read: { current }, set: {
                changes.append("kernel=\($0)")
                current = $0
            }, markOwned: {
                changes.append("owned=\($0)")
                owned = $0
            })
        }

        #expect(try apply(true) == .disabled)
        #expect(try apply(true) == nil)
        #expect(try apply(false) == .restored)
        #expect(changes == ["owned=true", "kernel=false", "kernel=true", "owned=false"])

        current = false
        changes.removeAll()
        #expect(try apply(true) == nil)
        #expect(try apply(false) == nil)
        #expect(!current)
        #expect(changes.isEmpty)
    }

    @Test func unsuccessfulRestorePreservesOwnershipForRetry() throws {
        var ownershipChanges: [Bool] = []
        #expect(throws: POSIXError.self) {
            try TSOWorkaround.reconcile(enabled: false, owned: true, read: { false },
                                        set: { _ in throw POSIXError(.EPERM) },
                                        markOwned: { ownershipChanges.append($0) })
        }
        #expect(ownershipChanges.isEmpty)
    }
}
