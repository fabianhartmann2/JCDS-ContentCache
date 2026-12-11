import Darwin
import Foundation
import PlatformIPC

struct CacheStore: Sendable {
    let root: String
    private var packages: String { "\(root)/packages" }
    private var temporary: String { "\(root)/temp" }
    private var index: String { "\(root)/index" }
    let controlSocket: String

    init(root: String, controlSocket: String? = nil) throws {
        self.root = root
        self.controlSocket = controlSocket ?? "\(root)/control.sock"
        if root == CacheSetting.cacheRoot.defaultValue?.string {
            let parent = URL(fileURLWithPath: root).deletingLastPathComponent().path
            try CacheDirectoryPermissions.prepare(parent, cacheRoot: root)
        }
        for path in [root, packages, temporary, index] {
            try CacheDirectoryPermissions.prepare(path, cacheRoot: root)
        }
        guard let published = try Self.info(at: packages), let pending = try Self.info(at: temporary),
              published.st_dev == pending.st_dev else {
            throw CacheError.invalidStore
        }
    }

    func lockHelper() throws -> Int32 {
        let fd = open("\(root)/helper.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CacheError.invalidStore }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw CacheError.invalidStore
        }
        return fd
    }

    func cleanAbandonedTransfers() throws {
        if let metadata = try Self.info(at: controlSocket) {
            guard (metadata.st_mode & S_IFMT) == S_IFSOCK, metadata.st_uid == geteuid(),
                  unlink(controlSocket) == 0 else { throw CacheError.invalidStore }
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: temporary) {
            guard name.hasSuffix(".part"), let id = UUID(uuidString: String(name.dropLast(5))),
                  name == "\(id.uuidString).part" else { continue }
            let path = partPath(id)
            guard let metadata = try Self.info(at: path), (metadata.st_mode & S_IFMT) == S_IFREG,
                  metadata.st_uid == geteuid(), unlink(path) == 0 else { throw CacheError.invalidStore }
        }
    }

    func createPart(_ id: UUID) throws -> FileHandle {
        let fd = open(partPath(id), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CacheError.invalidStore }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else {
            close(fd)
            discard(id)
            throw CacheError.invalidStore
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func openPart(_ id: UUID) throws -> FileHandle? { try openRegular(partPath(id), protectFromEviction: true) }

    func openFinal(_ package: PackageSpec) throws -> FileHandle? {
        guard let file = try openRegular(finalPath(package), protectFromEviction: true) else { return nil }
        guard try Self.info(of: file).st_size == package.length else { throw CacheError.invalidStore }
        _ = futimens(file.fileDescriptor, nil)
        return file
    }

    func openCached(name: String) throws -> (PackageSpec, FileHandle)? {
        guard let package = try indexedPackage(named: name), let file = try openFinal(package) else { return nil }
        return (package, file)
    }

    func cachedPackageDetails(named name: String) throws -> CachedPackageDetails? {
        guard let package = try indexedPackage(named: name), let file = try openRegular(finalPath(package)) else { return nil }
        defer { try? file.close() }
        let info = try Self.info(of: file)
        guard info.st_size == package.length else { throw CacheError.invalidStore }
        let accessedAt = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        return CachedPackageDetails(identity: .init(name: name, instance: Self.instance(of: info)),
                                    sizeBytes: info.st_size, sha3: package.sha3, publishedAt: Self.publicationDate(of: file),
                                    lastAccessAt: accessedAt)
    }

    func removeCachedPackage(_ identity: CachedPackageIdentity) throws -> Int64 {
        guard PackagePath.isValidFilename(identity.name), (1...128).contains(identity.instance.utf8.count) else {
            throw CachedPackageError.invalidPackage
        }
        guard let package = try indexedPackage(named: identity.name) else { throw CachedPackageError.changed }
        // Anchor the unlink to the checked packages directory. The app supplies a
        // catalog name and an instance ID, never a filesystem path.
        let directory = open(packages, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw CachedPackageError.storage }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            throw CachedPackageError.storage
        }
        let entry = package.storeKey + ".pkg"
        guard let file = try openRegular(entry, relativeTo: directory) else { throw CachedPackageError.changed }
        defer { try? file.close() }
        let current = try Self.info(of: file)
        guard current.st_size == package.length, Self.instance(of: current) == identity.instance else {
            throw CachedPackageError.changed
        }
        // Gateway responses and inflight transfers hold shared locks. An old file
        // descriptor can survive an eviction, so confirm the directory entry again.
        guard flock(file.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? CachedPackageError.busy : .storage
        }
        guard let bound = try Self.info(at: entry, relativeTo: directory), Self.sameFile(bound, current),
              try indexedPackage(named: identity.name) == package else { throw CachedPackageError.changed }
        guard unlinkat(directory, entry, 0) == 0 else { throw CachedPackageError.storage }
        // Preserve the catalog index, as with automatic eviction. It is safe for
        // concurrent publishers to update it and lookups still require the file.
        return current.st_size
    }

    private func indexedPackage(named name: String) throws -> PackageSpec? {
        guard PackagePath.isValidFilename(name) else { throw CacheError.invalidPackagePath }
        guard let record = try openRegular(indexPath(name)) else { return nil }
        defer { try? record.close() }
        guard let data = try record.read(upToCount: 4097), data.count <= 4096,
              let package = try? JSONDecoder().decode(PackageSpec.self, from: data),
              package.name == name else { throw CacheError.invalidStore }
        return package
    }

    private static func instance(of info: stat) -> String {
        "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
    }

    private static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_ino == rhs.st_ino && lhs.st_dev == rhs.st_dev
    }

    static func inventoryVersion(root: String) throws -> String? {
        guard let packages = try info(at: root + "/packages"), let index = try info(at: root + "/index") else { return nil }
        return [packages, index].map { info in
            "\(instance(of: info)):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        }.joined(separator: "|")
    }

    func isPresent(_ id: UUID) throws -> Bool { try Self.info(at: partPath(id)) != nil }

    func length(of file: FileHandle) throws -> Int64 { try Self.info(of: file).st_size }

    func isPublished(_ file: FileHandle, for package: PackageSpec) throws -> Bool {
        guard let final = try Self.info(at: finalPath(package)), (final.st_mode & S_IFMT) == S_IFREG else { return false }
        let current = try Self.info(of: file)
        return Self.sameFile(current, final)
    }

    private static let publicationAttribute = "ch.appfruit.jcds-cache.published-at"

    func publish(_ id: UUID, as package: PackageSpec) throws {
        var publishedAt = Date.now.timeIntervalSince1970.bitPattern.littleEndian
        _ = withUnsafeBytes(of: &publishedAt) {
            setxattr(partPath(id), Self.publicationAttribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        guard renamex_np(partPath(id), finalPath(package), UInt32(RENAME_EXCL)) == 0 else {
            throw CacheError.invalidStore
        }
        try recordPublication(package)
    }

    // The index points only to verified files. If writing it fails, a later lookup
    // with the same catalog metadata can repair it without downloading again.
    func recordPublication(_ package: PackageSpec) throws {
        let data = try JSONEncoder().encode(package)
        try data.write(to: URL(fileURLWithPath: indexPath(package.name)), options: .atomic)
    }

    func discard(_ id: UUID) { _ = unlink(partPath(id)) }

    func availableBytes() throws -> Int64 { try volumeSpace().available }

    func volumeSpace() throws -> (available: Int64, total: Int64) {
        var volume = statfs()
        guard statfs(packages, &volume) == 0, volume.f_blocks > 0, volume.f_bsize > 0 else {
            throw CacheError.invalidStore
        }
        func bytes(_ blocks: UInt64) -> Int64 {
            let (count, overflow) = blocks.multipliedReportingOverflow(by: UInt64(volume.f_bsize))
            return overflow ? .max : Int64(clamping: count)
        }
        return (bytes(volume.f_bavail), bytes(volume.f_blocks))
    }

    /// Preserve the old cache so an unsuccessful activation can always resume it.
    func migratePublishedFiles(from source: CacheStore, check: () throws -> Void) throws {
        let original = URL(fileURLWithPath: source.root).resolvingSymlinksInPath().path
        let destination = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        if original == destination { return }
        guard !destination.hasPrefix(original + "/"), !original.hasPrefix(destination + "/") else {
            throw CacheError.invalidStore
        }

        let stagingDirectory = open(temporary, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stagingDirectory >= 0 else { throw CacheError.invalidStore }
        defer { close(stagingDirectory) }

        for name in try FileManager.default.contentsOfDirectory(atPath: source.index).sorted() {
            try check()
            guard name.hasSuffix(".json"), let record = try source.openRegular(source.index + "/" + name) else { continue }
            defer { try? record.close() }
            guard let data = try record.read(upToCount: 4097), data.count <= 4096,
                  let stored = try? JSONDecoder().decode(PackageSpec.self, from: data),
                  let package = try? PackageSpec(name: stored.name, length: stored.length, sha3: stored.sha3),
                  name == PackageSpec.nameKey(package.name) + ".json" else { throw CacheError.invalidStore }
            guard let input = try source.openRegular(source.finalPath(package), protectFromEviction: true) else { continue }
            defer { try? input.close() }
            guard try source.length(of: input) == package.length else { throw CacheError.invalidStore }

            let final = finalPath(package)
            if let existing = try openRegular(final) {
                defer { try? existing.close() }
                guard try length(of: existing) == package.length else { throw CacheError.invalidStore }
            } else {
                let id = UUID()
                let staging = partPath(id)
                defer { discard(id) }
                // APFS can clone on the same volume. Across volumes, copy through
                // the validated file descriptors and preserve timestamps and xattrs.
                let name = "\(id.uuidString).part"
                if fclonefileat(input.fileDescriptor, stagingDirectory, name, 0) != 0 {
                    let output = try createPart(id)
                    defer { try? output.close() }
                    guard fcopyfile(input.fileDescriptor, output.fileDescriptor, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
                        throw CacheError.invalidStore
                    }
                    try output.synchronize()
                }
                try check()
                guard renamex_np(staging, final, UInt32(RENAME_EXCL)) == 0 else { throw CacheError.invalidStore }
            }
            try recordPublication(package)
        }
    }

    func metricsInstanceID(directory: String) throws -> UUID {
        let path = directory + "/metrics-instance-id"
        if let file = try openRegular(path) {
            defer { try? file.close() }
            let bytes = try file.read(upToCount: 37) ?? Data()
            guard let value = String(data: bytes, encoding: .utf8), let id = UUID(uuidString: value) else {
                throw CacheError.invalidStore
            }
            return id
        }

        let id = UUID()
        try Data(id.uuidString.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        guard chmod(path, 0o600) == 0 else { throw CacheError.invalidStore }
        return id
    }

    func metricsInventory(policy: MetricsInventoryPolicy) throws -> MetricsSnapshot.Inventory {
        let files = FileManager.default
        var summary = MetricsSnapshot.Inventory(inventoryMode: policy.mode.rawValue)
        var indexed: [String: PackageSpec] = [:]
        var inventory: [MetricsSnapshot.Inventory.Package] = []
        for name in try files.contentsOfDirectory(atPath: index) where Self.isStoreEntry(name, suffix: ".json") {
            guard let file = try? openRegular("\(index)/\(name)") else { continue }
            defer { try? file.close() }
            guard let data = try? file.read(upToCount: 4097), data.count <= 4096,
                  let package = try? JSONDecoder().decode(PackageSpec.self, from: data),
                  name == PackageSpec.nameKey(package.name) + ".json" else { continue }
            summary.indexEntries += 1
            indexed[package.storeKey + ".pkg"] = package
        }

        for name in try files.contentsOfDirectory(atPath: packages) {
            guard let info = try? Self.info(at: "\(packages)/\(name)") else { continue }
            guard Self.isStoreEntry(name, suffix: ".pkg"), (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == geteuid() else {
                summary.unsafeEntries += 1
                continue
            }
            summary.packageCount += 1
            summary.packageBytes = Self.add(summary.packageBytes, info.st_size)
            if let package = indexed[name] {
                if policy.mode == .full, info.st_size == package.length {
                    let timestamp = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
                    inventory.append(.init(filename: package.name, sizeBytes: info.st_size,
                                           lastAccessAt: Date(timeIntervalSince1970: timestamp)))
                }
            } else {
                summary.unindexedEntries += 1
            }
        }
        for name in try files.contentsOfDirectory(atPath: temporary) {
            guard let info = try? Self.info(at: "\(temporary)/\(name)"), (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == geteuid() else { continue }
            summary.temporaryCount += 1
            summary.temporaryBytes = Self.add(summary.temporaryBytes, info.st_size)
        }
        if policy.mode == .full {
            inventory.sort { $0.filename < $1.filename }
            summary.packages = Array(inventory.prefix(policy.itemLimit))
            summary.inventoryTotal = inventory.count
            summary.inventoryReturned = min(policy.itemLimit, inventory.count)
            summary.inventoryTruncated = inventory.count > policy.itemLimit
        }
        return summary
    }

    func makeRoom(for length: Int64, reservations: [UUID: PackageSpec], policy: CachePolicy,
                  cleanup: inout CleanupMetrics, onEviction: ((Int64, TimeInterval?) -> Void)? = nil) throws -> Bool {
        cleanup.lastResult = "failed"
        defer { cleanup.lastCompletedAt = .now }
        let reservedRemaining = try reservations.reduce(Int64(0)) { total, reservation in
            let (id, package) = reservation
            let part = try Self.info(at: partPath(id))
            // An absent part has already been published or discarded.
            return Self.add(total, part.map { max(0, package.length - $0.st_size) } ?? 0)
        }
        let freeNeeded = Self.add(Self.add(policy.minimumFreeBytes, reservedRemaining), length)
        if policy.maximumCacheBytes == nil, try availableBytes() >= freeNeeded {
            cleanup.lastResult = "not_required"
            return true
        }

        let protectedNames = Set(reservations.values.map { "\($0.storeKey).pkg" })
        let candidates = try storedPackages()
        let evictable = candidates.filter { !protectedNames.contains($0.name) }
        // Active reservations include both bytes written and future bytes. Published
        // entries that still have a reservation must only count once.
        let reserved = reservations.values.reduce(Int64(0)) { Self.add($0, $1.length) }
        let reclaimable = evictable.reduce(Int64(0)) { Self.add($0, $1.size) }
        var used = Self.add(reserved, reclaimable)
        if let limit = policy.maximumCacheBytes, Self.add(reserved, length) > limit {
            cleanup.lastResult = "target_not_reached"
            return false
        }
        guard Self.add(try availableBytes(), reclaimable) >= freeNeeded else {
            cleanup.lastResult = "target_not_reached"
            return false
        }
        func fits() throws -> Bool {
            let withinLimit = policy.maximumCacheBytes.map { Self.add(used, length) <= $0 } ?? true
            return withinLimit ? try availableBytes() >= freeNeeded : false
        }
        if try fits() {
            cleanup.lastResult = "not_required"
            return true
        }
        for candidate in evictable {
            if try evict(candidate, onEviction: onEviction) {
                cleanup.removedFilesTotal += 1
                cleanup.removedBytesTotal = Self.add(cleanup.removedBytesTotal, candidate.size)
                used -= candidate.size
                if try fits() {
                    cleanup.lastResult = "target_reached"
                    return true
                }
            }
        }
        cleanup.lastResult = "target_not_reached"
        return false
    }

    private struct StoredPackage {
        let name: String
        let size: Int64
        let lastUse: timespec
        let created: timespec
    }

    private func storedPackages() throws -> [StoredPackage] {
        try FileManager.default.contentsOfDirectory(atPath: packages).compactMap { name -> StoredPackage? in
            guard Self.isStoreEntry(name, suffix: ".pkg"),
                  let stat = try Self.info(at: "\(packages)/\(name)"), (stat.st_mode & S_IFMT) == S_IFREG,
                  stat.st_uid == geteuid() else { return nil }
            return StoredPackage(name: name, size: stat.st_size, lastUse: stat.st_mtimespec, created: stat.st_birthtimespec)
        }.sorted { lhs, rhs in
            (lhs.lastUse.tv_sec, lhs.lastUse.tv_nsec, lhs.created.tv_sec, lhs.created.tv_nsec, lhs.name) <
                (rhs.lastUse.tv_sec, rhs.lastUse.tv_nsec, rhs.created.tv_sec, rhs.created.tv_nsec, rhs.name)
        }
    }

    private static func isStoreEntry(_ name: String, suffix: String) -> Bool {
        let digest = name.dropLast(suffix.count).utf8
        return name.hasSuffix(suffix) && digest.count == 64
            && digest.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func evict(_ candidate: StoredPackage, onEviction: ((Int64, TimeInterval?) -> Void)?) throws -> Bool {
        let path = "\(packages)/\(candidate.name)"
        guard let file = try openRegular(path) else { return false }
        defer { try? file.close() }
        guard flock(file.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { return false }
        let current = try Self.info(of: file)
        guard current.st_mtimespec.tv_sec == candidate.lastUse.tv_sec, current.st_mtimespec.tv_nsec == candidate.lastUse.tv_nsec,
              let entry = try Self.info(at: path), Self.sameFile(entry, current) else { return false }
        guard unlink(path) == 0 else { return false }
        onEviction?(candidate.size, Self.publicationDate(of: file).map { Date.now.timeIntervalSince($0) })
        return true
    }

    private static func publicationDate(of file: FileHandle) -> Date? {
        var raw: UInt64 = 0
        let count = withUnsafeMutableBytes(of: &raw) {
            fgetxattr(file.fileDescriptor, Self.publicationAttribute, $0.baseAddress, $0.count, 0, 0)
        }
        let stored = Double(bitPattern: UInt64(littleEndian: raw))
        guard count == MemoryLayout<UInt64>.size, stored > 0, stored <= Date.now.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: stored)
    }

    private static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : sum
    }

    private func partPath(_ id: UUID) -> String { "\(temporary)/\(id.uuidString).part" }
    private func finalPath(_ package: PackageSpec) -> String { "\(packages)/\(package.storeKey).pkg" }
    private func indexPath(_ filename: String) -> String { "\(index)/\(PackageSpec.nameKey(filename)).json" }

    private func openRegular(_ path: String, protectFromEviction: Bool = false, relativeTo directory: Int32 = AT_FDCWD) throws -> FileHandle? {
        let fd = openat(directory, path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw CacheError.invalidStore }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let metadata = try Self.info(of: file)
        guard (metadata.st_mode & S_IFMT) == S_IFREG, metadata.st_uid == geteuid() else {
            throw CacheError.invalidStore
        }
        if protectFromEviction, flock(fd, LOCK_SH | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { throw CacheError.invalidStore }
            return nil
        }
        return file
    }

    private static func info(at path: String, relativeTo directory: Int32 = AT_FDCWD) throws -> stat? {
        var metadata = stat()
        if fstatat(directory, path, &metadata, AT_SYMLINK_NOFOLLOW) == 0 { return metadata }
        if errno == ENOENT { return nil }
        throw CacheError.invalidStore
    }

    private static func info(of file: FileHandle) throws -> stat {
        var metadata = stat()
        guard fstat(file.fileDescriptor, &metadata) == 0 else { throw CacheError.invalidStore }
        return metadata
    }
}
