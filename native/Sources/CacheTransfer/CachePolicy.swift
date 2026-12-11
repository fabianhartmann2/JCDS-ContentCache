import PlatformIPC
import Foundation

struct CachePolicy: Decodable, Sendable {
    let minimumFreeBytes: Int64
    let maximumCacheBytes: Int64?
    let maxConcurrentFills: Int
    let fillQueueTimeoutSeconds: Int
    let fillQueueMaxLength: Int

    static let standard = Self(minimumFreeBytes: CacheSetting.defaultMinimumFreeBytes, maximumCacheBytes: nil,
                               maxConcurrentFills: FillLimit.defaultMaximum, fillQueueTimeoutSeconds: 30, fillQueueMaxLength: 0)

    init(minimumFreeBytes: Int64, maximumCacheBytes: Int64?, maxConcurrentFills: Int,
                 fillQueueTimeoutSeconds: Int, fillQueueMaxLength: Int) {
        self.minimumFreeBytes = minimumFreeBytes
        self.maximumCacheBytes = maximumCacheBytes
        self.maxConcurrentFills = maxConcurrentFills
        self.fillQueueTimeoutSeconds = fillQueueTimeoutSeconds
        self.fillQueueMaxLength = fillQueueMaxLength
    }

    private enum CodingKeys: String, CodingKey {
        case minimumFreeBytes, maximumCacheBytes, maxConcurrentFills, fillQueueTimeoutSeconds, fillQueueMaxLength
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self.standard
        let minimum = try values.decodeIfPresent(Int64.self, forKey: .minimumFreeBytes) ?? defaults.minimumFreeBytes
        let maximum = try values.decodeIfPresent(Int64.self, forKey: .maximumCacheBytes)
        let fills = try values.decodeIfPresent(Int.self, forKey: .maxConcurrentFills) ?? defaults.maxConcurrentFills
        let timeout = try values.decodeIfPresent(Int.self, forKey: .fillQueueTimeoutSeconds) ?? defaults.fillQueueTimeoutSeconds
        let limit = try values.decodeIfPresent(Int.self, forKey: .fillQueueMaxLength) ?? defaults.fillQueueMaxLength
        guard minimum >= 0, maximum.map({ $0 > 0 }) ?? true, (1...256).contains(fills),
              (1...300).contains(timeout), limit >= 0 else { throw CacheError.invalidPolicy }
        self.init(minimumFreeBytes: minimum, maximumCacheBytes: maximum, maxConcurrentFills: fills,
                  fillQueueTimeoutSeconds: timeout, fillQueueMaxLength: limit)
    }
}
