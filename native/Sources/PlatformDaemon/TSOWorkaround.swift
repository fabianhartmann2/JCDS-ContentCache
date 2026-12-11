import CoreFoundation
import Darwin
import Foundation

struct TSOWorkaround: Sendable {
    private static let sysctlName = "net.inet.tcp.tso"
    private static let stateDomain = "ch.appfruit.jcds-cache.platform.helper"
    private static let ownershipKey = "TSODisabledOnBoot"

    let bootID: String

    enum Change: Equatable {
        case disabled, restored
    }

    static func systemTSOEnabled() throws -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(sysctlName, &value, &size, nil, 0) == 0 else { throw kernelError() }
        guard size == MemoryLayout<Int32>.size, value == 0 || value == 1 else { throw POSIXError(.EINVAL) }
        return value == 1
    }

    func reconcile(enabled: Bool) throws -> Change? {
        guard geteuid() == 0 else { throw POSIXError(.EPERM) }
        let savedBoot = CFPreferencesCopyValue(Self.ownershipKey as CFString, Self.stateDomain as CFString,
                                               kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? String
        if let savedBoot, savedBoot != bootID { try saveOwnership(nil) }
        return try Self.reconcile(enabled: enabled, owned: savedBoot == bootID,
                                  read: Self.systemTSOEnabled, set: Self.setSystemTSO,
                                  markOwned: { try saveOwnership($0 ? bootID : nil) })
    }

    static func reconcile(enabled: Bool, owned: Bool, read: () throws -> Bool,
                          set: (Bool) throws -> Void, markOwned: (Bool) throws -> Void) throws -> Change? {
        guard enabled || owned else { return nil }
        let current = try read()
        if enabled {
            guard current else { return nil }
            // Persist ownership before changing the kernel value so a helper restart can restore it.
            if !owned { try markOwned(true) }
            try set(false)
            return .disabled
        }
        if !current { try set(true) }
        try markOwned(false)
        return current ? nil : .restored
    }

    private func saveOwnership(_ boot: String?) throws {
        let key = Self.ownershipKey as CFString
        let domain = Self.stateDomain as CFString
        let user = kCFPreferencesCurrentUser
        let host = kCFPreferencesCurrentHost
        let previous = CFPreferencesCopyValue(key, domain, user, host)
        CFPreferencesSetValue(key, boot.map { $0 as CFString }, domain, user, host)
        guard CFPreferencesSynchronize(domain, user, host) else {
            CFPreferencesSetValue(key, previous, domain, user, host)
            _ = CFPreferencesSynchronize(domain, user, host)
            throw POSIXError(.EIO)
        }
    }

    private static func setSystemTSO(_ enabled: Bool) throws {
        var value: Int32 = enabled ? 1 : 0
        guard sysctlbyname(sysctlName, nil, nil, &value, MemoryLayout<Int32>.size) == 0 else { throw kernelError() }
    }

    private static func kernelError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
