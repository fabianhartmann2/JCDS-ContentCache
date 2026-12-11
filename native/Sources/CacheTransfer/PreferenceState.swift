import CoreFoundation
import Foundation
import PlatformIPC

/// Local preferences use their public keys and native plist values. Namespaced
/// keys hold the two-phase apply state in the same CFPreferences transaction.
enum PreferenceState {
    static let legacy = "CacheSettingsStateV1"
    private static let prefix = "_jcds."
    private static let active = prefix + "active."
    private static let pending = prefix + "candidate."
    private static let pendingLocal = prefix + "candidateLocal."
    private static let rejected = prefix + "rejected."
    private static let backup = prefix + "importActive."
    private static let backupLocal = prefix + "importLocal."
    private static let areas = ["", active, pending, pendingLocal, rejected, backup, backupLocal]
    private static let metadata = [
        "migrated", "failure", "rejected", "active.id", "active.tlsManaged", "active.tlsValidUntil",
        "candidate.id", "candidate.tlsManaged", "candidate.tlsValidUntil", "candidate.boot",
        "candidate.deadline", "candidate.gatewayPID", "candidate.helperPID",
        "import.id", "import.candidate", "importActive.id", "importActive.tlsManaged", "importActive.tlsValidUntil",
    ]

    static let keys = [legacy] + metadata.map { prefix + $0 } + areas.flatMap { area in
        CacheSetting.allCases.map { area + $0.rawValue }
    }

    static func decode(_ raw: [String: Any]) throws -> CachePreferences.State {
        if let previous = raw[legacy] {
            guard let data = previous as? Data,
                  let state = try? PropertyListDecoder().decode(CachePreferences.State.self, from: data)
            else { throw CacheSettingsError.persistence }
            return state
        }
        func values(_ area: String) -> [String: CacheSettingValue] {
            Dictionary(uniqueKeysWithValues: CacheSetting.allCases.compactMap { key in
                guard let entry = raw[area + key.rawValue],
                      let value = CachePreferences.preferenceValue(entry as CFPropertyList, as: key.kind)
                else { return nil }
                return (key.rawValue, value)
            })
        }

        func revision(_ area: String) -> CachePreferences.Revision? {
            guard let id = (raw[area + "id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            return CachePreferences.Revision(id: id, values: values(area), tlsManaged: raw[area + "tlsManaged"] as? Bool,
                                              tlsValidUntil: raw[area + "tlsValidUntil"] as? Date)
        }
        var state = CachePreferences.State(local: values(""), confirmed: revision(active))
        state.migrated = (raw[prefix + "migrated"] as? Bool) == true
        state.failure = (raw[prefix + "failure"] as? String).flatMap(CacheSettingsSnapshot.Phase.init(rawValue:))
        if raw[prefix + "rejected"] as? Bool == true { state.rejected = values(rejected) }
        if let id = (raw[prefix + "import.id"] as? String).flatMap(UUID.init(uuidString:)) {
            let record = CachePreferences.ImportBackup(installed: id, local: values(backupLocal), confirmed: revision(backup))
            if raw[prefix + "import.candidate"] as? Bool != true { state.importBackup = record }
        }
        if let candidate = revision(pending) {
            guard let boot = raw[pending + "boot"] as? String, let deadline = raw[pending + "deadline"] as? Date
            else { throw CacheSettingsError.persistence }
            var readiness: [String: Int32] = [:]
            for service in Service.allCases {
                if let pid = raw[pending + service.rawValue + "PID"] as? Int32, pid > 0 {
                    readiness[service.rawValue] = pid
                }
            }
            var record: CachePreferences.ImportBackup?
            if let id = (raw[prefix + "import.id"] as? String).flatMap(UUID.init(uuidString:)),
               raw[prefix + "import.candidate"] as? Bool == true {
                record = CachePreferences.ImportBackup(installed: id, local: values(backupLocal), confirmed: revision(backup))
            }
            state.pending = CachePreferences.Pending(revision: candidate, local: values(pendingLocal), bootID: boot,
                                                     deadline: deadline, ready: readiness, importBackup: record)
        }
        return state
    }

    static func encode(_ state: CachePreferences.State) -> [String: Any] {
        var raw: [String: Any] = [:]
        func values(_ entries: [String: CacheSettingValue], area: String) {
            for (key, value) in entries {
                switch value {
                case .string(let text): raw[area + key] = text
                case .integer(let number): raw[area + key] = NSNumber(value: number)
                case .boolean(let value): raw[area + key] = value
                case .strings(let strings): raw[area + key] = strings
                }
            }
        }
        func revision(_ record: CachePreferences.Revision, area: String) {
            raw[area + "id"] = record.id.uuidString
            raw[area + "tlsManaged"] = record.tlsManaged
            raw[area + "tlsValidUntil"] = record.tlsValidUntil
            values(record.values, area: area)
        }
        values(state.local, area: "")
        if state.migrated { raw[prefix + "migrated"] = true }
        raw[prefix + "failure"] = state.failure?.rawValue
        if let current = state.confirmed { revision(current, area: active) }
        if let invalid = state.rejected {
            raw[prefix + "rejected"] = true
            values(invalid, area: rejected)
        }
        if let candidate = state.pending {
            revision(candidate.revision, area: pending)
            values(candidate.local, area: pendingLocal)
            raw[pending + "boot"] = candidate.bootID
            raw[pending + "deadline"] = candidate.deadline
            for (service, pid) in candidate.ready { raw[pending + service + "PID"] = NSNumber(value: pid) }
        }
        if let record = state.pending?.importBackup ?? state.importBackup {
            raw[prefix + "import.id"] = record.installed.uuidString
            raw[prefix + "import.candidate"] = state.pending?.importBackup != nil
            values(record.local, area: backupLocal)
            if let record = record.confirmed { revision(record, area: backup) }
        }
        return raw
    }
}
