import Darwin
import Foundation
import PlatformIPC

/// Bounded, aggregate diagnostic records. Paths, package names and credentials
/// never enter this log. Unified logging remains available for startup failures.
struct RuntimeLog: Sendable {
    let directory: String
    let service: Service
    let detailed: Bool
    let retentionDays: Int

    func record(_ event: String, at now: Date = .now) {
        let day = Int(now.timeIntervalSince1970 / 86_400)
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST,
              let names = try? safeDirectoryContents() else { return }
        let prefix = service.rawValue + "-"
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".log") {
            let path = directory + "/" + name
            guard let oldDay = Int(name.dropFirst(prefix.count).dropLast(4)),
                  oldDay <= day - retentionDays, "\(prefix)\(oldDay).log" == name else { continue }
            var stat = Darwin.stat()
            if lstat(path, &stat) == 0, stat.st_uid == geteuid(), (stat.st_mode & S_IFMT) == S_IFREG {
                _ = unlink(path)
            }
        }
        let filename = directory + "/" + prefix + "\(day).log"
        let fd = open(filename, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              (info.st_mode & S_IFMT) == S_IFREG, (info.st_mode & 0o077) == 0, info.st_size < 262_144 else { return }
        let line = now.ISO8601Format() + " " + event + "\n"
        _ = line.utf8CString.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count - 1) }
    }

    func metrics(_ status: CacheOperationalStatus) {
        if detailed {
            record("ready=\(status.ready) requests=\(status.traffic?.totals.requests ?? 0) "
                   + "local_hits=\(status.traffic?.totals.localHits ?? 0) request_failures=\(status.traffic?.totals.failures ?? 0) "
                   + "active=\(status.helper?.active ?? 0) queued=\(status.helper?.queued ?? 0) "
                   + "completed=\(status.helper?.completed ?? 0) failed=\(status.helper?.failed ?? 0)")
        }
    }

    private func safeDirectoryContents() throws -> [String] {
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_uid == geteuid(),
              (info.st_mode & S_IFMT) == S_IFDIR, (info.st_mode & 0o077) == 0 else { throw CacheError.invalidStore }
        return try FileManager.default.contentsOfDirectory(atPath: directory)
    }
}
