import PlatformIPC

public struct ObservabilityPolicy: Sendable {
    public let retentionDays: Int
    public let debug: Bool
    private static let retentionKey = CacheSetting.metricsRetentionDays.rawValue
    private static let debugKey = CacheSetting.metricsDebugMode.rawValue
    static let preferenceKeys: Set<String> = [retentionKey, debugKey]
    public static let standard = Self(values: [:])

    init(values: [String: CacheSettingValue]) {
        let days = values[Self.retentionKey]?.integer ?? 30
        retentionDays = (1...365).contains(days) ? Int(days) : 30
        debug = values[Self.debugKey]?.boolean == true
    }

    static func isValid(_ values: [String: CacheSettingValue]) -> Bool {
        let retentionValid = values[retentionKey].map { $0.integer.map { (1...365).contains($0) } == true } ?? true
        return retentionValid && (values[debugKey].map { $0.boolean != nil } ?? true)
    }
}
