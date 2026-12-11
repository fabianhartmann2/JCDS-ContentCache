import Foundation

struct PackageReader {
    let file: FileHandle
    let package: PackageSpec
    let store: CacheStore
    private var transfer: UUID?
    private var offset: Int64
    private let end: Int64
    private var lastProgress = ContinuousClock.now
    private let timeout: Duration = .seconds(35)

    init(
        file: FileHandle, package: PackageSpec, store: CacheStore,
        transfer: UUID? = nil, range: Range<Int64>? = nil
    ) throws {
        self.file = file
        self.package = package
        self.store = store
        self.transfer = transfer
        offset = range?.lowerBound ?? 0
        end = range?.upperBound ?? package.length
        try file.seek(toOffset: UInt64(offset))
    }

    mutating func next() async throws -> Data? {
        while offset < end {
            try Task.checkCancellation()
            try checkPublication()
            // A partial transfer may never send the complete advertised HTTP body.
            let limit = transfer == nil ? end : end - 1
            if offset < limit {
                let count = Int(min(64 * 1024, limit - offset))
                if let data = try file.read(upToCount: count), !data.isEmpty {
                    offset += Int64(data.count)
                    lastProgress = .now
                    return data
                }
                if transfer == nil { throw CacheError.invalidStore }
            }
            try await waitForProgress()
        }
        return nil
    }

    mutating func waitUntilPublished() async throws {
        var observedLength = try store.length(of: file)
        while transfer != nil {
            try Task.checkCancellation()
            try checkPublication()
            if transfer == nil { break }
            let length = try store.length(of: file)
            if length > observedLength {
                observedLength = length
                lastProgress = .now
            }
            try await waitForProgress()
        }
    }

    private mutating func checkPublication() throws {
        guard let transfer else { return }
        if try store.isPublished(file, for: package) {
            self.transfer = nil
        } else if try !store.isPresent(transfer) {
            // A rename between the two lookups can account for a missing part.
            guard try store.isPublished(file, for: package) else { throw CacheError.fillFailed }
            self.transfer = nil
        }
    }

    private func waitForProgress() async throws {
        guard ContinuousClock.now - lastProgress < timeout else { throw CacheError.fillTimedOut }
        try await Task.sleep(for: .milliseconds(25))
    }
}

enum PackageRange {
    static func resolve(_ header: String, length: Int64) -> Range<Int64>? {
        guard header.hasPrefix("bytes=") else { return nil }
        let values = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard values.count == 2 else { return nil }
        if values[0].isEmpty {
            guard let suffix = number(values[1]), suffix > 0 else { return nil }
            return length - min(length, suffix)..<length
        }
        guard let start = number(values[0]), start < length else { return nil }
        if values[1].isEmpty { return start..<length }
        guard let last = number(values[1]), last >= start else { return nil }
        return start..<(min(length - 1, last) + 1)
    }

    private static func number(_ value: Substring) -> Int64? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(value)
    }
}
